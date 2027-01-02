package main

import (
	"database/sql"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

var fingerprintPattern = regexp.MustCompile(`^[a-f0-9]{64}$`)

func intField(body map[string]any,key string)(int,bool,bool){
	value,exists:=body[key];if !exists{return 0,false,false}
	number,ok:=value.(float64);if !ok||number!=float64(int(number)){return 0,true,false}
	return int(number),true,true
}
func boolField(body map[string]any,key string)(bool,bool,bool){
	value,exists:=body[key];if !exists{return false,false,false};v,ok:=value.(bool);return v,true,ok
}
func floatField(body map[string]any,key string)(float64,bool,bool){
	value,exists:=body[key];if !exists{return 0,false,false};v,ok:=value.(float64);return v,true,ok
}
func (a *application) restartVPN()error{
	if env("ENGINE_UUID_FILE","")!=""{return nil} // Gateway enforces customer UUIDs before translation.
	host:=env("DOCKER_HOST","tcp://docker-proxy:2375")
	host=strings.TrimPrefix(host,"tcp://")
	parts:=strings.SplitN(host,":",2);if len(parts)!=2{return fmt.Errorf("invalid Docker API address")}
	port,err:=strconv.Atoi(parts[1]);if err!=nil{return fmt.Errorf("invalid Docker API port")}
	client:=&http.Client{Timeout:8*time.Second}
	req,err:=http.NewRequest(http.MethodPost,fmt.Sprintf("http://%s:%d/v1.44/containers/pncam-vless/restart?t=10",parts[0],port),nil)
	if err!=nil{return err}
	response,err:=client.Do(req);if err!=nil{return fmt.Errorf("Docker could not restart the VPN service: %w",err)}
	defer response.Body.Close()
	detail,_:=io.ReadAll(io.LimitReader(response.Body,1024))
	if response.StatusCode!=http.StatusNoContent&&response.StatusCode!=http.StatusNotModified{
		return fmt.Errorf("Docker could not restart the VPN service (HTTP %d): %s",response.StatusCode,strings.TrimSpace(string(detail)))
	}
	return nil
}
func (a *application) createAccount(w http.ResponseWriter,r *http.Request,body map[string]any){
	name:="VPN user"
	if raw,exists:=body["name"];exists{var ok bool;name,ok=raw.(string);if !ok{writeJSON(w,400,map[string]string{"error":"Invalid UUID/name or account limits"});return}}
	requested:=""
	if raw,exists:=body["uuid"];exists&&raw!=nil&&raw!=""&&raw!=false&&raw!=float64(0){requested=fmt.Sprint(raw)}
	if requested==""{requested=newUUID()};requested=strings.ToLower(requested)
	deviceLimit,exists,valid:=intField(body,"deviceLimit");if !exists{deviceLimit=1;valid=true}
	hwidLimit,exists,validHWID:=intField(body,"hwidLimit");if !exists{hwidLimit=0;validHWID=true}
	validityDays,exists,validValidity:=intField(body,"validityDays");if !exists{validityDays=0;validValidity=true}
	bandwidthGB,exists,validBandwidth:=floatField(body,"bandwidthLimitGb");if !exists{bandwidthGB=0;validBandwidth=true}
	ipLimit,exists,validIP:=intField(body,"clientIpLimit");if !exists{ipLimit=0;validIP=true}
	if !uuidPattern.MatchString(requested)||utf8.RuneCountInString(name)>64||!valid||deviceLimit<1||deviceLimit>a.maxConnections||!validHWID||hwidLimit<0||hwidLimit>1000||!validValidity||validityDays<0||validityDays>36500||!validBandwidth||bandwidthGB<0||bandwidthGB>1000000||!validIP||ipLimit<0||ipLimit>65535{
		writeJSON(w,400,map[string]string{"error":"Invalid UUID/name or account limits"});return
	}
	if strings.TrimSpace(name)==""{name="VPN user"}else{name=strings.TrimSpace(name)}
	quota:=int64(bandwidthGB*1e9+0.5)
	_,err:=a.db.Exec(`INSERT INTO accounts(uuid,name,enabled,created_at,device_limit,hwid_limit,peak_devices,validity_days,bandwidth_limit_bytes,used_bytes,client_ip_limit)
		VALUES(?,?,1,?,?,?,0,?,?,0,?)`,requested,name,utcNow(),deviceLimit,hwidLimit,validityDays,quota,ipLimit)
	if err!=nil{
		if strings.Contains(strings.ToLower(err.Error()),"unique"){writeJSON(w,409,map[string]string{"error":"UUID already exists"});return}
		writeJSON(w,500,map[string]string{"error":"Could not save account"});return
	}
	if err=a.syncUUIDs();err!=nil{writeJSON(w,503,map[string]any{"error":err.Error(),"saved":true});return}
	if err=a.restartVPN();err!=nil{writeJSON(w,503,map[string]any{"error":err.Error(),"saved":true});return}
	writeJSON(w,201,map[string]any{"account":map[string]any{"uuid":requested,"name":name,"enabled":true,"deviceLimit":deviceLimit,"hwidLimit":hwidLimit,"peakDevices":0,"validityDays":validityDays,"firstUsedAt":nil,"expiresAt":nil,"bandwidthLimitGb":bandwidthGB,"bandwidthLimitBytes":quota,"usedBytes":0,"clientIpLimit":ipLimit,"clientIps":[]string{}}})
}

func (a *application) accountMutation(w http.ResponseWriter,r *http.Request){
	if !a.requireAuth(w,r){return}
	id:=strings.ToLower(strings.TrimPrefix(r.URL.Path,"/api/accounts/"))
	if !uuidPattern.MatchString(id){writeJSON(w,404,map[string]string{"error":"Not found"});return}
	switch r.Method{
	case http.MethodPatch:
		body,err:=readJSON(r);if err!=nil{writeJSON(w,400,map[string]string{"error":err.Error()});return}
		a.patchAccount(w,id,body)
	case http.MethodDelete:
		a.deleteAccount(w,id)
	default:writeJSON(w,405,map[string]string{"error":"Method not allowed"})
	}
}
func (a *application) patchAccount(w http.ResponseWriter,id string,body map[string]any){
	enabled,hasEnabled,validEnabled:=boolField(body,"enabled")
	name,validName:=body["name"].(string);_,hasName:=body["name"];if !hasName{validName=true}
	deviceLimit,hasDevice,validDevice:=intField(body,"deviceLimit")
	hwidLimit,hasHWID,validHWID:=intField(body,"hwidLimit")
	validityDays,hasValidity,validValidity:=intField(body,"validityDays")
	bandwidthGB,hasBandwidth,validBandwidth:=floatField(body,"bandwidthLimitGb")
	ipLimit,hasIP,validIP:=intField(body,"clientIpLimit")
	restartValidity,hasRestart,validRestart:=boolField(body,"restartValidity")
	resetIPs,hasReset,validReset:=boolField(body,"resetClientIps")
	if (hasEnabled&&!validEnabled)||(hasName&&(!validName||utf8.RuneCountInString(strings.TrimSpace(name))>64))||(hasDevice&&(!validDevice||deviceLimit<1||deviceLimit>a.maxConnections))||(hasHWID&&(!validHWID||hwidLimit<0||hwidLimit>1000))||(hasValidity&&(!validValidity||validityDays<0||validityDays>36500))||(hasBandwidth&&(!validBandwidth||bandwidthGB<0||bandwidthGB>1000000))||(hasIP&&(!validIP||ipLimit<0||ipLimit>65535))||(hasRestart&&!validRestart)||(hasReset&&!validReset){
		writeJSON(w,400,map[string]string{"error":"Invalid account settings"});return
	}
	tx,err:=a.db.Begin();if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer tx.Rollback()
	var exists int;if err=tx.QueryRow("SELECT 1 FROM accounts WHERE uuid=?",id).Scan(&exists);errors.Is(err,sql.ErrNoRows){writeJSON(w,404,map[string]string{"error":"Account not found"});return}else if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return}
	if hasEnabled{_,err=tx.Exec("UPDATE accounts SET enabled=? WHERE uuid=?",boolInt(enabled),id)}
	if err==nil&&hasName{_,err=tx.Exec("UPDATE accounts SET name=? WHERE uuid=?",strings.TrimSpace(name),id)}
	if err==nil&&hasDevice{_,err=tx.Exec("UPDATE accounts SET device_limit=? WHERE uuid=?",deviceLimit,id)}
	if err==nil&&hasHWID{_,err=tx.Exec("UPDATE accounts SET hwid_limit=? WHERE uuid=?",hwidLimit,id)}
	if err==nil&&hasValidity{
		var first sql.NullString
		if err=tx.QueryRow("SELECT first_used_at FROM accounts WHERE uuid=?",id).Scan(&first);err==nil{
			if restartValidity&&first.Valid&&first.String!=""{first=sql.NullString{String:utcNow(),Valid:true}}
			var expiry any
			if first.Valid&&first.String!=""&&validityDays>0{
				start,parseErr:=time.Parse(time.RFC3339Nano,first.String);if parseErr!=nil{err=fmt.Errorf("invalid existing first-use timestamp")}else{expiry=start.Add(time.Duration(validityDays)*24*time.Hour).Format("2006-01-02T15:04:05.000000000Z07:00")}
			}
			if err==nil{_,err=tx.Exec("UPDATE accounts SET validity_days=?,first_used_at=?,expires_at=? WHERE uuid=?",validityDays,nullString(first),expiry,id)}
		}
	}
	if err==nil&&hasBandwidth{_,err=tx.Exec("UPDATE accounts SET bandwidth_limit_bytes=? WHERE uuid=?",int64(bandwidthGB*1e9+0.5),id)}
	if err==nil&&hasIP{_,err=tx.Exec("UPDATE accounts SET client_ip_limit=? WHERE uuid=?",ipLimit,id)}
	if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not update account"});return}
	if (hasEnabled&&!enabled)||(hasReset&&resetIPs){_,err=tx.Exec("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",id,"",utcNow())}
	if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not queue disconnect"});return}
	if err=tx.Commit();err!=nil{writeJSON(w,500,map[string]string{"error":"Could not update account"});return}
	if hasEnabled||(hasValidity||hasBandwidth)&&!(hasReset&&resetIPs){
		if hasEnabled{if err=a.syncUUIDs();err==nil{err=a.restartVPN()}}else{_,err=a.db.Exec("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",id,"",utcNow())}
		if err!=nil{writeJSON(w,503,map[string]any{"error":err.Error(),"saved":true});return}
	}
	var row struct{UUID,Name,Created string;Enabled bool;Device,HWID,Peak,Validity,IP int;First,Expiry sql.NullString;Quota,Used int64}
	err=a.db.QueryRow("SELECT uuid,name,created_at,enabled,device_limit,hwid_limit,peak_devices,validity_days,first_used_at,expires_at,bandwidth_limit_bytes,used_bytes,client_ip_limit FROM accounts WHERE uuid=?",id).Scan(&row.UUID,&row.Name,&row.Created,&row.Enabled,&row.Device,&row.HWID,&row.Peak,&row.Validity,&row.First,&row.Expiry,&row.Quota,&row.Used,&row.IP)
	if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not read updated account"});return}
	var first,expiry any;if row.First.Valid{first=row.First.String};if row.Expiry.Valid{expiry=row.Expiry.String}
	writeJSON(w,200,map[string]any{"account":map[string]any{"uuid":row.UUID,"name":row.Name,"enabled":row.Enabled,"createdAt":row.Created,"deviceLimit":row.Device,"hwidLimit":row.HWID,"peakDevices":row.Peak,"validityDays":row.Validity,"firstUsedAt":first,"expiresAt":expiry,"bandwidthLimitBytes":row.Quota,"bandwidthLimitGb":float64(row.Quota)/1e9,"usedBytes":row.Used,"clientIpLimit":row.IP}})
}
func nullString(v sql.NullString)any{if !v.Valid{return nil};return v.String}
func boolInt(v bool)int{if v{return 1};return 0}
func (a *application) deleteAccount(w http.ResponseWriter,id string){
	tx,err:=a.db.Begin();if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return};defer tx.Rollback()
	result,err:=tx.Exec("DELETE FROM accounts WHERE uuid=?",id);if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not delete account"});return};count,_:=result.RowsAffected();if count==0{writeJSON(w,404,map[string]string{"error":"Account not found"});return}
	if _,err=tx.Exec("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",id,"",utcNow());err!=nil{writeJSON(w,500,map[string]string{"error":"Could not queue disconnect"});return}
	if err=tx.Commit();err!=nil{writeJSON(w,500,map[string]string{"error":"Could not delete account"});return}
	if err=a.syncUUIDs();err==nil{err=a.restartVPN()};if err!=nil{writeJSON(w,503,map[string]any{"error":err.Error(),"saved":true});return};writeJSON(w,200,map[string]bool{"ok":true})
}
func (a *application) deviceMutation(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodPost{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};if !a.requireAuth(w,r){return};body,err:=readJSON(r);if err!=nil{writeJSON(w,400,map[string]string{"error":err.Error()});return}
	id,_:=body["uuid"].(string);id=strings.ToLower(id);fp,_:=body["fingerprint"].(string);fp=strings.ToLower(fp)
	if !uuidPattern.MatchString(id)||!fingerprintPattern.MatchString(fp){writeJSON(w,400,map[string]string{"error":"Invalid UUID or device fingerprint"});return}
	var exists int;if err=a.db.QueryRow("SELECT 1 FROM accounts WHERE uuid=?",id).Scan(&exists);errors.Is(err,sql.ErrNoRows){writeJSON(w,404,map[string]string{"error":"Account not found"});return}else if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return}
	if r.URL.Path=="/api/devices/ban"{
		reason,_:=body["reason"].(string);if reason==""{reason="Blocked by administrator"};if len(reason)>160{reason=reason[:160]}
		stamp:=utcNow();_,err=a.db.Exec("INSERT OR REPLACE INTO device_bans(uuid,fingerprint,reason,banned_at) VALUES(?,?,?,?)",id,fp,reason,stamp)
		if err==nil{_,err=a.db.Exec("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",id,fp,stamp)}
	}else{_,err=a.db.Exec("DELETE FROM device_bans WHERE uuid=? AND fingerprint=?",id,fp)}
	if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not update device ban"});return};writeJSON(w,200,map[string]bool{"ok":true})
}
func (a *application) disconnect(w http.ResponseWriter,r *http.Request){
	if r.Method!=http.MethodPost{writeJSON(w,405,map[string]string{"error":"Method not allowed"});return};if !a.requireAuth(w,r){return};body,err:=readJSON(r);if err!=nil{writeJSON(w,400,map[string]string{"error":err.Error()});return}
	id,_:=body["uuid"].(string);id=strings.ToLower(id);if !uuidPattern.MatchString(id){writeJSON(w,400,map[string]string{"error":"Invalid UUID"});return}
	if _,err=a.db.Exec("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",id,"",utcNow());err!=nil{writeJSON(w,500,map[string]string{"error":"Could not queue disconnect"});return};writeJSON(w,200,map[string]bool{"ok":true})
}
func (a *application) deleteDevices(w http.ResponseWriter,r *http.Request){
	if !a.requireAuth(w,r){return};id:=strings.ToLower(r.URL.Query().Get("uuid"));if !uuidPattern.MatchString(id){writeJSON(w,400,map[string]string{"error":"Invalid UUID"});return}
	var exists int;if err:=a.db.QueryRow("SELECT 1 FROM accounts WHERE uuid=?",id).Scan(&exists);errors.Is(err,sql.ErrNoRows){writeJSON(w,404,map[string]string{"error":"Account not found"});return}else if err!=nil{writeJSON(w,500,map[string]string{"error":"Database error"});return}
	if _,err:=a.db.Exec("DELETE FROM devices WHERE uuid=?",id);err!=nil{writeJSON(w,500,map[string]string{"error":"Could not clear devices"});return};writeJSON(w,200,map[string]bool{"ok":true,"bansPreserved":true})
}
