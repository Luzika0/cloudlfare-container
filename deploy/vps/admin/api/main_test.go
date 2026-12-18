package main

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	_ "github.com/mattn/go-sqlite3"
)

func testApp(t *testing.T) *application {
	t.Helper()
	dir:=t.TempDir()
	t.Setenv("DATA_DIR",dir)
	t.Setenv("VLESS_UUID_FILE",filepath.Join(dir,"vless-uuids"))
	t.Setenv("BOOTSTRAP_UUID","11111111-1111-4111-8111-111111111111")
	t.Setenv("SETUP_TOKEN","test-setup-token")
	a,err:=newApplication()
	if err!=nil{t.Fatalf("newApplication: %v",err)}
	t.Cleanup(func(){_ = a.db.Close()})
	return a
}

func requestJSON(t *testing.T,h http.Handler,method,path string,body any,token string)(int,map[string]any){
	t.Helper()
	var raw []byte
	if body!=nil{var err error;raw,err=json.Marshal(body);if err!=nil{t.Fatal(err)}}
	req:=httptest.NewRequest(method,path,bytes.NewReader(raw))
	if body!=nil{req.Header.Set("Content-Type","application/json")}
	if token!=""{req.Header.Set("Authorization","Bearer "+token)}
	rec:=httptest.NewRecorder();h.ServeHTTP(rec,req)
	var result map[string]any
	if rec.Body.Len()>0{_ = json.Unmarshal(rec.Body.Bytes(),&result)}
	return rec.Code,result
}

func TestLegacySchemaIsPreservedAndExtended(t *testing.T){
	dir:=t.TempDir();dbPath:=filepath.Join(dir,"pncam.sqlite3")
	db,err:=sql.Open("sqlite3",dbPath);if err!=nil{t.Fatal(err)}
	defer db.Close()
	_,err=db.Exec(`CREATE TABLE accounts(uuid TEXT PRIMARY KEY,name TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,created_at TEXT NOT NULL);
	INSERT INTO accounts(uuid,name,enabled,created_at) VALUES('22222222-2222-4222-8222-222222222222','Existing user',1,'2026-01-01T00:00:00Z');`)
	if err!=nil{t.Fatal(err)}
	if err=initializeSchema(db);err!=nil{t.Fatal(err)}
	var name string
	if err=db.QueryRow("SELECT name FROM accounts WHERE uuid=?","22222222-2222-4222-8222-222222222222").Scan(&name);err!=nil{t.Fatalf("legacy account was not preserved: %v",err)}
	if name!="Existing user"{t.Fatalf("legacy account changed: %q",name)}
	var count int
	if err=db.QueryRow("SELECT COUNT(*) FROM pragma_table_info('accounts') WHERE name='bandwidth_limit_bytes'").Scan(&count);err!=nil||count!=1{t.Fatalf("expected additive quota column, count=%d err=%v",count,err)}
}

func TestSetupLoginAndProtectedSettings(t *testing.T){
	a:=testApp(t);h:=a.handler()
	status,payload:=requestJSON(t,h,http.MethodGet,"/api/setup/status",nil,"")
	if status!=200||payload["configured"]!=false{t.Fatalf("setup status: %d %#v",status,payload)}
	status,_=requestJSON(t,h,http.MethodGet,"/api/settings",nil,"")
	if status!=401{t.Fatalf("settings without auth status=%d",status)}
	status,payload=requestJSON(t,h,http.MethodPost,"/api/setup",map[string]any{"setupToken":"test-setup-token","password":"correct-horse-battery"},"")
	if status!=201||payload["ok"]!=true{t.Fatalf("setup: %d %#v",status,payload)}
	status,payload=requestJSON(t,h,http.MethodPost,"/api/login",map[string]any{"password":"correct-horse-battery"},"")
	if status!=200{t.Fatalf("login: %d %#v",status,payload)}
	token,ok:=payload["token"].(string);if !ok||len(token)<40{t.Fatalf("invalid session token: %#v",payload)}
	status,payload=requestJSON(t,h,http.MethodGet,"/api/settings",nil,token)
	if status!=200||payload["transport"]!="ws"||payload["path"]!="/ws"{t.Fatalf("settings: %d %#v",status,payload)}
	status,_=requestJSON(t,h,http.MethodPost,"/api/logout",nil,token)
	if status!=200{t.Fatalf("logout status=%d",status)}
	status,_=requestJSON(t,h,http.MethodGet,"/api/settings",nil,token)
	if status!=401{t.Fatalf("revoked session still authorized: %d",status)}
}

func TestUUIDFileContainsOnlyEnabledAccounts(t *testing.T){
	a:=testApp(t)
	_,err:=a.db.Exec("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,?,?)","33333333-3333-4333-8333-333333333333","Disabled",0,utcNow())
	if err!=nil{t.Fatal(err)}
	if err=a.syncUUIDs();err!=nil{t.Fatal(err)}
	got,err:=os.ReadFile(a.uuidFile);if err!=nil{t.Fatal(err)}
	if string(got)!="11111111-1111-4111-8111-111111111111"{t.Fatalf("unexpected UUID file: %q",got)}
}


func loginTestAdmin(t *testing.T,a *application) string {
	t.Helper()
	h:=a.handler()
	status,_:=requestJSON(t,h,http.MethodPost,"/api/setup",map[string]any{"setupToken":"test-setup-token","password":"correct-horse-battery"},"")
	if status!=201{t.Fatalf("setup status=%d",status)}
	status,payload:=requestJSON(t,h,http.MethodPost,"/api/login",map[string]any{"password":"correct-horse-battery"},"")
	if status!=200{t.Fatalf("login status=%d body=%#v",status,payload)}
	token,ok:=payload["token"].(string);if !ok{t.Fatalf("missing token: %#v",payload)}
	return token
}

func TestAccountPatchAndDeviceMutationRoutes(t *testing.T){
	a:=testApp(t);token:=loginTestAdmin(t,a);h:=a.handler()
	id:="11111111-1111-4111-8111-111111111111"
	status,payload:=requestJSON(t,h,http.MethodPatch,"/api/accounts/"+id,map[string]any{"name":"Renamed user"} ,token)
	if status!=200{t.Fatalf("account patch: %d %#v",status,payload)}
	var name string
	if err:=a.db.QueryRow("SELECT name FROM accounts WHERE uuid=?",id).Scan(&name);err!=nil||name!="Renamed user"{t.Fatalf("name update failed: %q %v",name,err)}
	fp:="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	status,_=requestJSON(t,h,http.MethodPost,"/api/devices/ban",map[string]any{"uuid":id,"fingerprint":fp,"reason":"test ban"},token)
	if status!=200{t.Fatalf("device ban status=%d",status)}
	var bans int
	if err:=a.db.QueryRow("SELECT COUNT(*) FROM device_bans WHERE uuid=? AND fingerprint=?",id,fp).Scan(&bans);err!=nil||bans!=1{t.Fatalf("ban not saved: %d %v",bans,err)}
	status,_=requestJSON(t,h,http.MethodPost,"/api/devices/unban",map[string]any{"uuid":id,"fingerprint":fp},token)
	if status!=200{t.Fatalf("device unban status=%d",status)}
	if err:=a.db.QueryRow("SELECT COUNT(*) FROM device_bans WHERE uuid=? AND fingerprint=?",id,fp).Scan(&bans);err!=nil||bans!=0{t.Fatalf("ban not removed: %d %v",bans,err)}
	status,_=requestJSON(t,h,http.MethodPost,"/api/disconnect",map[string]any{"uuid":id},token)
	if status!=200{t.Fatalf("disconnect status=%d",status)}
	var requests int
	if err:=a.db.QueryRow("SELECT COUNT(*) FROM disconnect_requests WHERE uuid=?",id).Scan(&requests);err!=nil||requests<2{t.Fatalf("disconnect requests missing: %d %v",requests,err)}
}
