package main

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	_ "github.com/mattn/go-sqlite3"
)

const (
	passwordIterations = 310000
	sessionLifetime    = 8 * time.Hour
	maxBodyBytes       = 16384
)

var (
	uuidPattern = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	loginMu sync.Mutex
	loginFailures = map[string]loginAttempt{}
)

type loginAttempt struct { Count int; WindowStart, BlockedUntil int64 }

type application struct {
	db *sql.DB
	uuidFile, domain, vpnAddress, setupToken string
	maxConnections int
}

func env(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" { return v }
	return fallback
}

func openDatabase() (*sql.DB, error) {
	dir := env("DATA_DIR", "/data")
	if err := os.MkdirAll(dir, 0750); err != nil { return nil, err }
	path := filepath.Join(dir, "pncam.sqlite3")
	db, err := sql.Open("sqlite3", "file:"+path+"?_busy_timeout=10000&_journal_mode=WAL&_synchronous=NORMAL&_txlock=immediate")
	if err != nil { return nil, err }
	db.SetMaxOpenConns(8); db.SetMaxIdleConns(4); db.SetConnMaxLifetime(0)
	if err = db.Ping(); err != nil { db.Close(); return nil, err }
	if err = initializeSchema(db); err != nil { db.Close(); return nil, err }
	return db, nil
}

// initializeSchema mirrors the legacy Python API's additive migrations. It never
// drops, renames, or recreates existing tables or user data.
func initializeSchema(db *sql.DB) error {
	statements := []string{
		`CREATE TABLE IF NOT EXISTS admin(id INTEGER PRIMARY KEY CHECK(id=1), salt TEXT NOT NULL, password_hash TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS accounts(
			uuid TEXT PRIMARY KEY, name TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
			created_at TEXT NOT NULL, device_limit INTEGER NOT NULL DEFAULT 1,
			hwid_limit INTEGER NOT NULL DEFAULT 0, peak_devices INTEGER NOT NULL DEFAULT 0)`,
		`CREATE TABLE IF NOT EXISTS devices(
			uuid TEXT NOT NULL, fingerprint TEXT NOT NULL, model TEXT NOT NULL, os TEXT NOT NULL,
			client TEXT NOT NULL, first_seen TEXT NOT NULL, last_seen TEXT NOT NULL, last_ip TEXT NOT NULL DEFAULT '',
			PRIMARY KEY(uuid,fingerprint))`,
		`CREATE TABLE IF NOT EXISTS device_bans(
			uuid TEXT NOT NULL, fingerprint TEXT NOT NULL, reason TEXT NOT NULL, banned_at TEXT NOT NULL,
			PRIMARY KEY(uuid,fingerprint))`,
		`CREATE TABLE IF NOT EXISTS active_sessions(
			session_id TEXT PRIMARY KEY, uuid TEXT NOT NULL, fingerprint TEXT NOT NULL DEFAULT '',
			connected_at TEXT NOT NULL, client_ip TEXT NOT NULL DEFAULT '')`,
		`CREATE TABLE IF NOT EXISTS disconnect_requests(
			id INTEGER PRIMARY KEY AUTOINCREMENT, uuid TEXT NOT NULL, fingerprint TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS sessions(token_hash TEXT PRIMARY KEY, expires_at INTEGER NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS service_nonces(nonce TEXT PRIMARY KEY, expires_at INTEGER NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS resellers(id TEXT PRIMARY KEY,name TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,price_scale INTEGER NOT NULL DEFAULT 100000,balance_minor INTEGER NOT NULL DEFAULT 0,created_at TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS reseller_customers(reseller_id TEXT NOT NULL,account_uuid TEXT NOT NOT NULL,PRIMARY KEY(reseller_id,account_uuid))`,
		`CREATE TABLE IF NOT EXISTS subscription_plans(id TEXT PRIMARY KEY,name TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,validity_days INTEGER NOT NULL DEFAULT 30,bandwidth_bytes INTEGER NOT NULL DEFAULT 0,public_ip_limit INTEGER NOT NULL DEFAULT 1,price_minor INTEGER NOT NULL DEFAULT 149,currency TEXT NOT NULL DEFAULT 'USD',created_at TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS payments(id TEXT PRIMARY KEY,tenant_type TEXT NOT NULL,tenant_id TEXT NOT NULL,plan_id TEXT NOT NULL DEFAULT '',account_uuid TEXT NOT NULL DEFAULT '',currency TEXT NOT NULL,amount_minor INTEGER NOT NULL,provider TEXT NOT NULL,status TEXT NOT NULL,receipt_path TEXT NOT NULL DEFAULT '',idempotency_key TEXT NOT NULL UNIQUE,created_at TEXT NOT NULL,expires_at TEXT,reviewed_at TEXT)`,
		`CREATE TABLE IF NOT EXISTS reseller_ledger(id INTEGER PRIMARY KEY AUTOINCREMENT,reseller_id TEXT NOT NULL,delta_minor INTEGER NOT NULL,balance_after_minor INTEGER NOT NULL,reason TEXT NOT NULL,reference_id TEXT NOT NULL DEFAULT '',created_at TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS vpn_nodes(id TEXT PRIMARY KEY,name TEXT NOT NULL,region TEXT NOT NULL DEFAULT 'SG',hostname TEXT NOT NULL DEFAULT '',public_ip TEXT NOT NULL DEFAULT '',state TEXT NOT NULL DEFAULT 'pending',weight INTEGER NOT NULL DEFAULT 100,capacity INTEGER NOT NULL DEFAULT 0,last_heartbeat TEXT,software_version TEXT NOT NULL DEFAULT '',monthly_cost_minor INTEGER NOT NULL DEFAULT 0)`,
		`CREATE TABLE IF NOT EXISTS audit_log(id INTEGER PRIMARY KEY AUTOINCREMENT,actor TEXT NOT NULL,action TEXT NOT NULL,target TEXT NOT NULL DEFAULT '',details TEXT NOT NULL DEFAULT '',created_at TEXT NOT NULL)`,
	}
	for _, statement := range statements { if _, err := db.Exec(statement); err != nil { return err } }
	columns := map[string]string{"device_limit":"INTEGER NOT NULL DEFAULT 1","hwid_limit":"INTEGER NOT NULL DEFAULT 0","peak_devices":"INTEGER NOT NULL DEFAULT 0","validity_days":"INTEGER NOT NULL DEFAULT 0","first_used_at":"TEXT","expires_at":"TEXT","bandwidth_limit_bytes":"INTEGER NOT NULL DEFAULT 0","used_bytes":"INTEGER NOT NULL DEFAULT 0","client_ip_limit":"INTEGER NOT NULL DEFAULT 0"}
	rows, err := db.Query("PRAGMA table_info(accounts)"); if err != nil { return err }
	existing := map[string]bool{}
	for rows.Next() { var cid, notnull, pk int; var name, typ string; var def any; if err=rows.Scan(&cid,&name,&typ,&notnull,&def,&pk); err != nil { rows.Close(); return err }; existing[name]=true }
	if err=rows.Err(); err != nil { rows.Close(); return err }; rows.Close()
	for name, definition := range columns { if !existing[name] { if _,err=db.Exec("ALTER TABLE accounts ADD COLUMN "+name+" "+definition); err != nil { return err } } }
	rows,err=db.Query("PRAGMA table_info(active_sessions)"); if err != nil { return err }
	hasClientIP:=false
	for rows.Next() { var cid, notnull, pk int; var name, typ string; var def any; if err=rows.Scan(&cid,&name,&typ,&notnull,&def,&pk); err != nil { rows.Close(); return err }; if name=="client_ip" { hasClientIP=true } }
	if err=rows.Err(); err != nil { rows.Close(); return err }; rows.Close()
	if !hasClientIP { if _,err=db.Exec("ALTER TABLE active_sessions ADD COLUMN client_ip TEXT NOT NULL DEFAULT ''"); err != nil { return err } }
	return nil
}

func newApplication() (*application,error) {
	db,err:=openDatabase(); if err!=nil{return nil,err}
	dataDir:=env("DATA_DIR","/data")
	domain:=env("DOMAIN","")
	vpnAddress:=env("VPN_ADDRESS",domain)
	a:=&application{db:db,uuidFile:env("VLESS_UUID_FILE",filepath.Join(dataDir,"vless-uuids")),domain:domain,vpnAddress:vpnAddress,setupToken:env("SETUP_TOKEN",""),maxConnections:3200}
	if n,e:=strconv.Atoi(env("PNCAM_SERVER_MAX_CONNECTIONS","3200"));e==nil&&n>0{a.maxConnections=n}
	bootstrap:=strings.ToLower(env("BOOTSTRAP_UUID",""));var count,adminCount int
	_ = db.QueryRow("SELECT COUNT(*) FROM accounts").Scan(&count);_ = db.QueryRow("SELECT COUNT(*) FROM admin WHERE id=1").Scan(&adminCount)
	if count==0&&adminCount==0&&uuidPattern.MatchString(bootstrap){_,err=db.Exec("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,1,?)",bootstrap,"Primary",utcNow());if err!=nil{db.Close();return nil,err}}
	if err=os.MkdirAll(filepath.Dir(a.uuidFile),0750);err!=nil{db.Close();return nil,err}
	if _,err=os.Stat(a.uuidFile);errors.Is(err,os.ErrNotExist){if err=os.WriteFile(a.uuidFile,[]byte{},0640);err!=nil{db.Close();return nil,err}}
	if err=a.syncUUIDs();err!=nil{db.Close();return nil,err}
	return a,nil
}

func utcNow() string { return time.Now().UTC().Format("2006-01-02T15:04:05.000000Z07:00") }
func randomHex(n int)(string,error){b:=make([]byte,n);if _,err:=rand.Read(b);err!=nil{return "",err};return hex.EncodeToString(b),nil}
func hashPassword(password,salt string)(string,error){saltBytes,err:=hex.DecodeString(salt);if err!=nil{return "",err};key,err:=pbkdf2.Key(sha256.New,password,saltBytes,passwordIterations,32);if err!=nil{return "",err};return hex.EncodeToString(key),nil}
func tokenHash(token string)string{sum:=sha256.Sum256([]byte(token));return hex.EncodeToString(sum[:])}
func randomURLToken(n int)(string,error){b:=make([]byte,n);if _,err:=rand.Read(b);err!=nil{return "",err};return base64.RawURLEncoding.EncodeToString(b),nil}

func (a *application) syncUUIDs()error{
	rows,err:=a.db.Query("SELECT uuid FROM accounts WHERE enabled=1 ORDER BY created_at");if err!=nil{return err};var values []string
	for rows.Next(){var id string;if err=rows.Scan(&id);err!=nil{rows.Close();return err};values=append(values,id)}
	if err=rows.Err();err!=nil{rows.Close();return err};rows.Close()
	tmp:=a.uuidFile+".tmp";if err=os.WriteFile(tmp,[]byte(strings.Join(values,",")),0640);err!=nil{return err};return os.Rename(tmp,a.uuidFile)
}
func writeJSON(w http.ResponseWriter,status int,value any){raw,err:=json.Marshal(value);if err!=nil{http.Error(w,"Internal server error",500);return};w.Header().Set("Content-Type","application/json; charset=utf-8");w.Header().Set("Cache-Control","no-store");w.Header().Set("X-Content-Type-Options","nosniff");w.Header().Set("Content-Length",strconv.Itoa(len(raw)));w.WriteHeader(status);_,_=w.Write(raw)}
func readJSON(r *http.Request)(map[string]any,error){
	defer r.Body.Close();raw,err:=io.ReadAll(io.LimitReader(r.Body,maxBodyBytes+1));if err!=nil{return nil,err};if len(raw)>maxBodyBytes{return nil,errors.New("Request body too large")}
	var body map[string]any;if err=json.Unmarshal(raw,&body);err!=nil{return nil,err};if body==nil{return map[string]any{},nil};return body,nil
}
func (a *application) authenticated(r *http.Request)bool{
	header:=r.Header.Get("Authorization");if !strings.HasPrefix(header,"Bearer "){return false};token:=strings.TrimPrefix(header,"Bearer ");var expiry int64
	if err:=a.db.QueryRow("SELECT expires_at FROM sessions WHERE token_hash=?",tokenHash(token)).Scan(&expiry);err!=nil{return false}
	if expiry<=time.Now().Unix(){_,_=a.db.Exec("DELETE FROM sessions WHERE token_hash=?",tokenHash(token));return false};return true
}
func (a *application) handler()http.Handler{
	mux:=http.NewServeMux();mux.HandleFunc("/",a.root)
	mux.HandleFunc("/health",func(w http.ResponseWriter,r *http.Request){if r.Method!=http.MethodGet{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};writeJSON(w,200,map[string]string{"status":"ok","service":"pncam-vps-admin"})})
	mux.Handle("/internal/v1/customer/accounts", a.serviceAuth(http.HandlerFunc(a.customerAccounts)))
	mux.Handle("/internal/v1/customer/accounts/", a.serviceAuth(http.HandlerFunc(a.customerAccount)))
	mux.HandleFunc("/api/setup/status",a.setupStatus);mux.HandleFunc("/api/setup",a.setup);mux.HandleFunc("/api/login",a.login);mux.HandleFunc("/api/logout",a.logout);mux.HandleFunc("/api/accounts",a.accounts);mux.HandleFunc("/api/accounts/",a.accountMutation);mux.HandleFunc("/api/settings",a.settings);mux.HandleFunc("/api/devices",a.devices);mux.HandleFunc("/api/devices/ban",a.deviceMutation);mux.HandleFunc("/api/devices/unban",a.deviceMutation);mux.HandleFunc("/api/disconnect",a.disconnect);return mux
}
func (a *application) root(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodGet{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};if r.URL.Path!="/"&&r.URL.Path!="/admin"&&r.URL.Path!="/admin/"{writeJSON(w,404,map[string]string{"error":"Not found"});return}
	raw,err:=os.ReadFile(filepath.Join("/app","index.html"));if err!=nil{writeJSON(w,500,map[string]string{"error":"Admin page unavailable"});return};w.Header().Set("Content-Type","text/html; charset=utf-8");w.Header().Set("Cache-Control","no-store");w.Header().Set("X-Frame-Options","DENY");w.WriteHeader(200);_,_=w.Write(raw)
}
func (a *application) setupStatus(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodGet{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};var configured bool;_ = a.db.QueryRow("SELECT EXISTS(SELECT 1 FROM admin WHERE id=1)").Scan(&configured);writeJSON(w,200,map[string]any{"configured":configured,"domain":a.domain,"vpnAddress":a.vpnAddress})
}
func (a *application) setup(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodPost{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};body,err:=readJSON(r);if err!=nil{writeJSON(w,400,map[string]string{"error":err.Error()});return}
	supplied,_:=body["setupToken"].(string);if a.setupToken==""||supplied==""||!constantEqual(supplied,a.setupToken){writeJSON(w,403,map[string]string{"error":"Invalid first-run setup token."});return}
	password,ok:=body["password"].(string);if !ok||utf8.RuneCountInString(password)<12||utf8.RuneCountInString(password)>256{writeJSON(w,400,map[string]string{"error":"Use an admin password with at least 12 characters."});return}
	tx,err:=a.db.Begin();if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer tx.Rollback()
	var exists bool;_ = tx.QueryRow("SELECT EXISTS(SELECT 1 FROM admin WHERE id=1)").Scan(&exists);if exists{writeJSON(w,409,map[string]string{"error":"Admin account is already configured."});return}
	salt,err:=randomHex(16);if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not create admin credentials"});return};digest,err:=hashPassword(password,salt);if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not hash admin password"});return}
	if _,err=tx.Exec("INSERT INTO admin(id,salt,password_hash) VALUES(1,?,?)",salt,digest);err!=nil{writeJSON(w,500,map[string]string{"error":"Could not save admin credentials"});return}
	var accounts int;_ = tx.QueryRow("SELECT COUNT(*) FROM accounts").Scan(&accounts);if accounts==0{if _,err=tx.Exec("INSERT INTO accounts(uuid,name,enabled,created_at) VALUES(?,?,1,?)",newUUID(),"Primary",utcNow());err!=nil{writeJSON(w,500,map[string]string{"error":"Could not create primary account"});return}}
	if err=tx.Commit();err!=nil{writeJSON(w,500,map[string]string{"error":"Could not save admin credentials"});return};if err=a.syncUUIDs();err!=nil{writeJSON(w,503,map[string]any{"error":err.Error(),"saved":true});return};writeJSON(w,201,map[string]bool{"ok":true})
}
func constantEqual(a,b string)bool{if len(a)!=len(b){return false};var v byte;for i:=range a{v|=a[i]^b[i]};return v==0}
func newUUID()string{b:=make([]byte,16);if _,err:=rand.Read(b);err!=nil{return ""};b[6]=(b[6]&0x0f)|0x40;b[8]=(b[8]&0x3f)|0x80;h:=hex.EncodeToString(b);return h[:8]+"-"+h[8:12]+"-"+h[12:16]+"-"+h[16:20]+"-"+h[20:]}
func (a *application) login(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodPost{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};body,err:=readJSON(r);if err!=nil{writeJSON(w,400,map[string]string{"error":err.Error()});return}
	ip:="";if host,_,e:=net.SplitHostPort(r.RemoteAddr);e==nil{ip=host}else{ip=r.RemoteAddr}
	now:=time.Now().Unix();loginMu.Lock();attempt,exists:=loginFailures[ip];if exists&&attempt.BlockedUntil>now{loginMu.Unlock();writeJSON(w,429,map[string]string{"error":"Too many failed logins. Wait five minutes and try again."});return};if exists&&now-attempt.WindowStart>900{delete(loginFailures,ip);exists=false};loginMu.Unlock()
	password,ok:=body["password"].(string);var salt,stored string;err=a.db.QueryRow("SELECT salt,password_hash FROM admin WHERE id=1").Scan(&salt,&stored);if errors.Is(err,sql.ErrNoRows){writeJSON(w,409,map[string]string{"error":"Create the admin password first."});return};if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return}
	actual,hashErr:=hashPassword(password,salt);if !ok||hashErr!=nil||!constantEqual(actual,stored){loginMu.Lock();attempt,exists=loginFailures[ip];if !exists{attempt=loginAttempt{WindowStart:now}};attempt.Count++;if attempt.Count>=5{attempt.BlockedUntil=now+300};loginFailures[ip]=attempt;loginMu.Unlock();writeJSON(w,401,map[string]string{"error":"Invalid password"});return}
	loginMu.Lock();delete(loginFailures,ip);loginMu.Unlock();token,err:=randomURLToken(32);if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not create session"});return};if _,err=a.db.Exec("INSERT INTO sessions(token_hash,expires_at) VALUES(?,?)",tokenHash(token),time.Now().Unix()+int64(sessionLifetime.Seconds()));err!=nil{writeJSON(w,500,map[string]string{"error":"Could not create session"});return};writeJSON(w,200,map[string]any{"token":token,"expiresIn":int(sessionLifetime.Seconds())})
}
func (a *application) logout(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodPost{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};token:=strings.TrimPrefix(r.Header.Get("Authorization"),"Bearer ");if _,err:=a.db.Exec("DELETE FROM sessions WHERE token_hash=?",tokenHash(token));err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};writeJSON(w,200,map[string]bool{"ok":true})
}
func (a *application) requireAuth(w http.ResponseWriter,r *http.Request)bool{if !a.authenticated(r){writeJSON(w,401,map[string]string{"error":"Unauthorized"});return false};return true}
func (a *application) settings(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodGet{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};if !a.requireAuth(w,r){return};address:=a.vpnAddress;if address==""{address=a.domain};writeJSON(w,200,map[string]any{"domain":a.domain,"vpnAddress":a.vpnAddress,"addressHost":address,"sniHost":a.domain,"wsHost":a.domain,"port":443,"transport":"ws","path":"/ws","maxConnections":a.maxConnections})
}
func (a *application) accounts(w http.ResponseWriter,r *http.Request){
	if !a.requireAuth(w,r){return};if r.Method==http.MethodPost{body,err:=readJSON(r);if err!=nil{writeJSON(w,400,map[string]string{"error":err.Error()});return};a.createAccount(w,r,body);return};if r.Method!=http.MethodGet{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return}
	rows,err:=a.db.Query(`SELECT uuid,name,enabled,created_at,device_limit,hwid_limit,peak_devices,validity_days,first_used_at,expires_at,bandwidth_limit_bytes,used_bytes,client_ip_limit,
		(SELECT COUNT(*) FROM devices d WHERE d.uuid=accounts.uuid) AS registered_devices,
		COALESCE((SELECT GROUP_CONCAT(DISTINCT client_ip) FROM active_sessions s WHERE s.uuid=accounts.uuid AND s.client_ip<>''),'') AS client_ips FROM accounts ORDER BY created_at`)
	if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer rows.Close()
	type account struct{UUID,Name string;Enabled bool;CreatedAt string;DeviceLimit,HWIDLimit,PeakDevices,RegisteredDevices,ValidityDays int;FirstUsedAt,ExpiresAt sql.NullString;BandwidthLimitBytes,UsedBytes int64;ClientIPLimit int;ClientIPs string}
	result:=[]map[string]any{}
	for rows.Next(){var v account;if err=rows.Scan(&v.UUID,&v.Name,&v.Enabled,&v.CreatedAt,&v.DeviceLimit,&v.HWIDLimit,&v.PeakDevices,&v.ValidityDays,&v.FirstUsedAt,&v.ExpiresAt,&v.BandwidthLimitBytes,&v.UsedBytes,&v.ClientIPLimit,&v.RegisteredDevices,&v.ClientIPs);err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};ips:=[]string{};for _,ip:=range strings.Split(v.ClientIPs,","){if ip!=""{ips=append(ips,ip)}};var firstUsed,expires any;if v.FirstUsedAt.Valid{firstUsed=v.FirstUsedAt.String};if v.ExpiresAt.Valid{expires=v.ExpiresAt.String};result=append(result,map[string]any{"uuid":v.UUID,"name":v.Name,"enabled":v.Enabled,"createdAt":v.CreatedAt,"deviceLimit":v.DeviceLimit,"hwidLimit":v.HWIDLimit,"peakDevices":v.PeakDevices,"registeredDevices":v.RegisteredDevices,"validityDays":v.ValidityDays,"firstUsedAt":firstUsed,"expiresAt":expires,"bandwidthLimitBytes":v.BandwidthLimitBytes,"bandwidthLimitGb":float64(v.BandwidthLimitBytes)/1e9,"usedBytes":v.UsedBytes,"clientIpLimit":v.ClientIPLimit,"clientIps":ips})}
	if err=rows.Err();err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};onlineRows,err:=a.db.Query("SELECT uuid,connected_at,fingerprint,client_ip FROM active_sessions");if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer onlineRows.Close();online:=[]map[string]any{}
	for onlineRows.Next(){var id,connected,fp,ip string;if err=onlineRows.Scan(&id,&connected,&fp,&ip);err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};online=append(online,map[string]any{"uuid":id,"connectedAt":connected,"fingerprint":fp,"clientIp":ip})};writeJSON(w,200,map[string]any{"accounts":result,"online":online})
}
func (a *application) devices(w http.ResponseWriter,r *http.Request){
	if r.Method==http.MethodDelete{a.deleteDevices(w,r);return};if r.Method!=http.MethodGet{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};if !a.requireAuth(w,r){return};id:=strings.ToLower(r.URL.Query().Get("uuid"));if !uuidPattern.MatchString(id){writeJSON(w,400,map[string]string{"error":"Invalid UUID"});return}
	var hwidLimit,peak int;err:=a.db.QueryRow("SELECT hwid_limit,peak_devices FROM accounts WHERE uuid=?",id).Scan(&hwidLimit,&peak);if errors.Is(err,sql.ErrNoRows){writeJSON(w,404,map[string]string{"error":"Account not found"});return};if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return}
	rows,err:=a.db.Query("SELECT fingerprint,model,os,client,first_seen,last_seen,last_ip FROM devices WHERE uuid=? ORDER BY last_seen DESC",id);if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer rows.Close()
	onlineRows,err:=a.db.Query("SELECT fingerprint FROM active_sessions WHERE uuid=?",id);if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};online:=map[string]bool{};for onlineRows.Next(){var fp string;if err=onlineRows.Scan(&fp);err!=nil{onlineRows.Close();writeJSON(w,500,map[string]string{"error":"Database error"});return};online[fp]=true};onlineRows.Close()
	devices:=[]map[string]any{};for rows.Next(){var fp,model,osName,client,first,last,ip string;if err=rows.Scan(&fp,&model,&osName,&client,&first,&last,&ip);err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};devices=append(devices,map[string]any{"fingerprint":fp,"model":model,"os":osName,"client":client,"firstSeen":first,"lastSeen":last,"lastIp":ip,"online":online[fp]})}
	banRows,err:=a.db.Query("SELECT fingerprint,reason,banned_at FROM device_bans WHERE uuid=?",id);if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer banRows.Close();bans:=[]map[string]any{};for banRows.Next(){var fp,reason,banned string;if err=banRows.Scan(&fp,&reason,&banned);err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};bans=append(bans,map[string]any{"fingerprint":fp,"reason":reason,"bannedAt":banned})};writeJSON(w,200,map[string]any{"devices":devices,"bans":bans,"peakDevices":peak,"hwidLimit":hwidLimit})
}
func main(){
	a,err:=newApplication();if err!=nil{log.Fatalf("initialize Go admin API: %v",err)};defer a.db.Close();addr:=env("ADMIN_API_ADDR","0.0.0.0:8081")
	server:=&http.Server{Addr:addr,Handler:a.handler(),ReadHeaderTimeout:5*time.Second,IdleTimeout:60*time.Second};log.Printf("Go Admin API listening on %s",addr)
	if err=server.ListenAndServe();err!=nil&&err!=http.ErrServerClosed{log.Fatal(fmt.Errorf("serve Go admin API: %w",err))}
}
