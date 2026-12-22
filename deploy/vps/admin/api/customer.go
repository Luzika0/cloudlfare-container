package main

import (
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
		"encoding/base64"
	"encoding/json"
		"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/url"
	"os"
	"database/sql"
		"strings"
	"sync"
	"time"
)

const (
	telegramIssuer = "https://oauth.telegram.org"
	telegramAuthURL = "https://oauth.telegram.org/auth"
	telegramTokenURL = "https://oauth.telegram.org/token"
	telegramJWKSURL = "https://oauth.telegram.org/.well-known/jwks.json"
	customerSessionCookie = "pncam_customer_session"
	customerSessionLifetime = 30 * 24 * time.Hour
)

type telegramLoginState struct {
	State string `json:"state"`
	Verifier string `json:"verifier"`
	Nonce string `json:"nonce"`
	ExpiresAt int64 `json:"expiresAt"`
}

type telegramTokenResponse struct {
	IDToken string `json:"id_token"`
	Error string `json:"error"`
	ErrorDescription string `json:"error_description"`
}

type telegramClaims struct {
	Issuer string `json:"iss"`
	Subject string `json:"sub"`
	Audience any `json:"aud"`
	ExpiresAt int64 `json:"exp"`
	IssuedAt int64 `json:"iat"`
	Nonce string `json:"nonce"`
	Name string `json:"name"`
	GivenName string `json:"given_name"`
	FamilyName string `json:"family_name"`
	Username string `json:"preferred_username"`
	Picture string `json:"picture"`
}

type telegramJWKSet struct {
	Keys []struct {
		Kid string `json:"kid"`
		Kty string `json:"kty"`
		Alg string `json:"alg"`
		Use string `json:"use"`
		N string `json:"n"`
		E string `json:"e"`
	} `json:"keys"`
}

var (
	telegramKeysMu sync.Mutex
	telegramKeys telegramJWKSet
	telegramKeysExpiry time.Time
)

func initializeCustomerSchema(db *sql.DB) error {
	statements := []string{
		`CREATE TABLE IF NOT EXISTS customers(
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			telegram_sub TEXT NOT NULL UNIQUE,
			telegram_username TEXT NOT NULL DEFAULT '',
			display_name TEXT NOT NULL DEFAULT '',
			photo_url TEXT NOT NULL DEFAULT '',
			status TEXT NOT NULL DEFAULT 'active',
			created_at TEXT NOT NULL,
			updated_at TEXT NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS customer_sessions(
			token_hash TEXT PRIMARY KEY,
			customer_id INTEGER NOT NULL,
			expires_at INTEGER NOT NULL,
			created_at TEXT NOT NULL)`,
		`CREATE INDEX IF NOT EXISTS idx_customer_sessions_customer ON customer_sessions(customer_id)`,
		`CREATE TABLE IF NOT EXISTS customer_accounts(
			customer_id INTEGER NOT NULL,
			account_uuid TEXT NOT NULL UNIQUE,
			created_at TEXT NOT NULL,
			PRIMARY KEY(customer_id, account_uuid))`,
		`CREATE INDEX IF NOT EXISTS idx_customer_accounts_customer ON customer_accounts(customer_id)`,
		`CREATE TABLE IF NOT EXISTS telegram_login_states(
			state TEXT PRIMARY KEY,
			verifier TEXT NOT NULL,
			nonce TEXT NOT NULL,
			expires_at INTEGER NOT NULL)`,
	}
	for _, statement := range statements {
		if _, err := db.Exec(statement); err != nil { return err }
	}
	return nil
}

func (a *application) telegramConfigured() bool {
	return env("TELEGRAM_CLIENT_ID", "") != "" &&
		env("TELEGRAM_CLIENT_SECRET", "") != "" &&
		env("TELEGRAM_REDIRECT_URL", "") != ""
}

func (a *application) telegramLoginStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet { writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error":"Method not allowed"}); return }
	if !a.telegramConfigured() { writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error":"Telegram login is not configured"}); return }

	state, err := randomURLToken(32); if err != nil { writeJSON(w, 500, map[string]string{"error":"Could not start login"}); return }
	verifier, err := randomURLToken(48); if err != nil { writeJSON(w, 500, map[string]string{"error":"Could not start login"}); return }
	nonce, err := randomURLToken(32); if err != nil { writeJSON(w, 500, map[string]string{"error":"Could not start login"}); return }
	expires := time.Now().Add(10*time.Minute).Unix()
	if _, err = a.db.Exec("DELETE FROM telegram_login_states WHERE expires_at <= ?", time.Now().Unix()); err != nil { writeJSON(w, 500, map[string]string{"error":"Could not start login"}); return }
	if _, err = a.db.Exec("INSERT INTO telegram_login_states(state,verifier,nonce,expires_at) VALUES(?,?,?,?)", state, verifier, nonce, expires); err != nil { writeJSON(w, 500, map[string]string{"error":"Could not start login"}); return }

	challengeBytes := sha256.Sum256([]byte(verifier))
	query := url.Values{}
	query.Set("client_id", env("TELEGRAM_CLIENT_ID", ""))
	query.Set("redirect_uri", env("TELEGRAM_REDIRECT_URL", ""))
	query.Set("response_type", "code")
	query.Set("scope", "openid profile")
	query.Set("state", state)
	query.Set("nonce", nonce)
	query.Set("code_challenge", base64.RawURLEncoding.EncodeToString(challengeBytes[:]))
	query.Set("code_challenge_method", "S256")
	http.Redirect(w, r, telegramAuthURL+"?"+query.Encode(), http.StatusFound)
}

func (a *application) telegramLoginCallback(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet { writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error":"Method not allowed"}); return }
	if !a.telegramConfigured() { writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error":"Telegram login is not configured"}); return }
	if r.URL.Query().Get("error") != "" { http.Redirect(w, r, "/portal?login=cancelled", http.StatusFound); return }
	code, state := r.URL.Query().Get("code"), r.URL.Query().Get("state")
	if code == "" || state == "" { writeJSON(w, 400, map[string]string{"error":"Invalid Telegram login response"}); return }

	var loginState telegramLoginState
	tx, err := a.db.Begin()
	if err != nil { writeJSON(w, 500, map[string]string{"error":"Could not complete login"}); return }
	err = tx.QueryRow("SELECT state,verifier,nonce,expires_at FROM telegram_login_states WHERE state=?", state).Scan(&loginState.State, &loginState.Verifier, &loginState.Nonce, &loginState.ExpiresAt)
	if err != nil { _ = tx.Rollback(); writeJSON(w, 400, map[string]string{"error":"Login session expired. Please try again."}); return }
	if _, err = tx.Exec("DELETE FROM telegram_login_states WHERE state=?", state); err != nil { _ = tx.Rollback(); writeJSON(w, 500, map[string]string{"error":"Could not complete login"}); return }
	if err = tx.Commit(); err != nil { writeJSON(w, 500, map[string]string{"error":"Could not complete login"}); return }
	if loginState.ExpiresAt <= time.Now().Unix() { writeJSON(w, 400, map[string]string{"error":"Login session expired. Please try again."}); return }

	tokens, err := exchangeTelegramCode(code, loginState.Verifier)
	if err != nil { writeJSON(w, 502, map[string]string{"error":"Telegram token exchange failed"}); return }
	claims, err := verifyTelegramIDToken(tokens.IDToken, env("TELEGRAM_CLIENT_ID", ""), loginState.Nonce)
	if err != nil { writeJSON(w, 401, map[string]string{"error":"Telegram identity could not be verified"}); return }
	if strings.TrimSpace(claims.Subject) == "" { writeJSON(w, 401, map[string]string{"error":"Telegram account identifier is missing"}); return }

	displayName := strings.TrimSpace(claims.Name)
	if displayName == "" { displayName = strings.TrimSpace(strings.TrimSpace(claims.GivenName + " " + claims.FamilyName)) }
	if displayName == "" { displayName = claims.Username }
	now := utcNow()
	_, err = a.db.Exec(`INSERT INTO customers(telegram_sub,telegram_username,display_name,photo_url,status,created_at,updated_at)
		VALUES(?,?,?,?, 'active',?,?)
		ON CONFLICT(telegram_sub) DO UPDATE SET telegram_username=excluded.telegram_username,
		display_name=excluded.display_name, photo_url=excluded.photo_url, updated_at=excluded.updated_at`,
		claims.Subject, claims.Username, displayName, claims.Picture, now, now)
	if err != nil { writeJSON(w, 500, map[string]string{"error":"Could not save customer profile"}); return }

	var customerID int64
	var status string
	if err = a.db.QueryRow("SELECT id,status FROM customers WHERE telegram_sub=?", claims.Subject).Scan(&customerID,&status); err != nil { writeJSON(w, 500, map[string]string{"error":"Could not load customer profile"}); return }
	if status != "active" { writeJSON(w, 403, map[string]string{"error":"This customer account is disabled"}); return }

	sessionToken, err := randomURLToken(32); if err != nil { writeJSON(w, 500, map[string]string{"error":"Could not create customer session"}); return }
	expires := time.Now().Add(customerSessionLifetime)
	if _, err = a.db.Exec("INSERT INTO customer_sessions(token_hash,customer_id,expires_at,created_at) VALUES(?,?,?,?)", tokenHash(sessionToken), customerID, expires.Unix(), now); err != nil {
		writeJSON(w, 500, map[string]string{"error":"Could not create customer session"}); return
	}
	http.SetCookie(w, &http.Cookie{Name:customerSessionCookie, Value:sessionToken, Path:"/", Expires:expires, MaxAge:int(customerSessionLifetime.Seconds()), HttpOnly:true, Secure:true, SameSite:http.SameSiteLaxMode})
	http.Redirect(w, r, "/portal", http.StatusFound)
}

func exchangeTelegramCode(code, verifier string) (*telegramTokenResponse, error) {
	form := url.Values{}
	form.Set("grant_type","authorization_code")
	form.Set("code",code)
	form.Set("redirect_uri",env("TELEGRAM_REDIRECT_URL",""))
	form.Set("client_id",env("TELEGRAM_CLIENT_ID",""))
	form.Set("code_verifier",verifier)
	req, err := http.NewRequest(http.MethodPost, telegramTokenURL, strings.NewReader(form.Encode()))
	if err != nil { return nil, err }
	req.Header.Set("Content-Type","application/x-www-form-urlencoded")
	req.SetBasicAuth(env("TELEGRAM_CLIENT_ID",""),env("TELEGRAM_CLIENT_SECRET",""))
	client := &http.Client{Timeout:12*time.Second}
	resp, err := client.Do(req); if err != nil { return nil, err }; defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20)); if err != nil { return nil, err }
	if resp.StatusCode != http.StatusOK { return nil, fmt.Errorf("telegram token endpoint returned %s",resp.Status) }
	var result telegramTokenResponse
	if err = json.Unmarshal(raw,&result); err != nil { return nil, err }
	if result.IDToken == "" { return nil, errors.New("Telegram did not return an ID token") }
	return &result,nil
}

func verifyTelegramIDToken(rawToken, clientID, expectedNonce string) (*telegramClaims,error) {
	parts := strings.Split(rawToken,".")
	if len(parts)!=3 { return nil, errors.New("malformed JWT") }
	headerBytes,err:=base64.RawURLEncoding.DecodeString(parts[0]);if err!=nil{return nil,err}
	var header struct{ Alg string `json:"alg"`; Kid string `json:"kid"` }
	if err=json.Unmarshal(headerBytes,&header);err!=nil{return nil,err}
	if header.Alg!="RS256" || header.Kid=="" { return nil,errors.New("unsupported JWT signing algorithm") }
	key,err:=telegramRSAKey(header.Kid);if err!=nil{return nil,err}
	signature,err:=base64.RawURLEncoding.DecodeString(parts[2]);if err!=nil{return nil,err}
	digest:=sha256.Sum256([]byte(parts[0]+"."+parts[1]))
	if err=rsa.VerifyPKCS1v15(key,crypto.SHA256,digest[:],signature);err!=nil{return nil,err}
	payload,err:=base64.RawURLEncoding.DecodeString(parts[1]);if err!=nil{return nil,err}
	var claims telegramClaims
	if err=json.Unmarshal(payload,&claims);err!=nil{return nil,err}
	now:=time.Now().Unix()
	if claims.Issuer!=telegramIssuer || !audienceContains(claims.Audience,clientID) || claims.ExpiresAt<=now || claims.IssuedAt>now+60 || claims.IssuedAt<now-24*60*60 || claims.Nonce!=expectedNonce {
		return nil,errors.New("JWT claims validation failed")
	}
	return &claims,nil
}

func audienceContains(audience any, expected string) bool {
	switch value:=audience.(type) {
	case string: return value==expected
	case []any: for _,item:=range value { if s,ok:=item.(string);ok&&s==expected{return true} }
	}
	return false
}

func telegramRSAKey(kid string) (*rsa.PublicKey,error) {
	telegramKeysMu.Lock()
	defer telegramKeysMu.Unlock()
	if time.Now().After(telegramKeysExpiry) || len(telegramKeys.Keys)==0 {
		client:=&http.Client{Timeout:8*time.Second}
		resp,err:=client.Get(telegramJWKSURL);if err!=nil{return nil,err}
		defer resp.Body.Close()
		if resp.StatusCode!=http.StatusOK{return nil,fmt.Errorf("JWKS returned %s",resp.Status)}
		raw,err:=io.ReadAll(io.LimitReader(resp.Body,1<<20));if err!=nil{return nil,err}
		var fresh telegramJWKSet;if err=json.Unmarshal(raw,&fresh);err!=nil{return nil,err}
		telegramKeys=fresh;telegramKeysExpiry=time.Now().Add(time.Hour)
	}
	for _,item:=range telegramKeys.Keys {
		if item.Kid!=kid || item.Kty!="RSA" || (item.Alg!=""&&item.Alg!="RS256") { continue }
		nBytes,err:=base64.RawURLEncoding.DecodeString(item.N);if err!=nil{return nil,err}
		eBytes,err:=base64.RawURLEncoding.DecodeString(item.E);if err!=nil{return nil,err}
		if len(eBytes)==0 || len(eBytes)>4{return nil,errors.New("invalid RSA exponent")}
		exponent:=0;for _,b:=range eBytes{exponent=exponent<<8|int(b)}
		if exponent<3 || exponent%2==0{return nil,errors.New("invalid RSA exponent")}
		return &rsa.PublicKey{N:new(big.Int).SetBytes(nBytes),E:exponent},nil
	}
	// A stale cache may have been rotated; refresh once on the next request.
	telegramKeysExpiry=time.Time{}
	return nil,errors.New("Telegram signing key not found")
}

func (a *application) customerFromRequest(r *http.Request) (int64,error) {
	cookie,err:=r.Cookie(customerSessionCookie);if err!=nil{return 0,err}
	var customerID,expires int64
	err=a.db.QueryRow("SELECT customer_id,expires_at FROM customer_sessions WHERE token_hash=?",tokenHash(cookie.Value)).Scan(&customerID,&expires)
	if err!=nil{return 0,err}
	if expires<=time.Now().Unix(){_,_=a.db.Exec("DELETE FROM customer_sessions WHERE token_hash=?",tokenHash(cookie.Value));return 0,errors.New("expired session")}
	var status string
	if err=a.db.QueryRow("SELECT status FROM customers WHERE id=?",customerID).Scan(&status);err!=nil||status!="active"{return 0,errors.New("customer disabled")}
	return customerID,nil
}

func (a *application) customerMe(w http.ResponseWriter,r *http.Request) {
	if r.Method!=http.MethodGet { writeJSON(w,405,map[string]string{"error":"Method not allowed"});return }
	customerID,err:=a.customerFromRequest(r);if err!=nil{writeJSON(w,401,map[string]string{"error":"Customer login required"});return}
	var subject,username,name,photo string
	if err=a.db.QueryRow("SELECT telegram_sub,telegram_username,display_name,photo_url FROM customers WHERE id=?",customerID).Scan(&subject,&username,&name,&photo);err!=nil{writeJSON(w,500,map[string]string{"error":"Could not load customer"});return}
	writeJSON(w,200,map[string]any{"customer":map[string]any{"telegramId":subject,"username":username,"name":name,"photoUrl":photo}})
}

func (a *application) customerAccounts(w http.ResponseWriter,r *http.Request) {
	if r.Method!=http.MethodGet { writeJSON(w,405,map[string]string{"error":"Method not allowed"});return }
	customerID,err:=a.customerFromRequest(r);if err!=nil{writeJSON(w,401,map[string]string{"error":"Customer login required"});return}
	rows,err:=a.db.Query(`SELECT a.uuid,a.name,a.enabled,a.created_at,a.device_limit,a.hwid_limit,a.peak_devices,
		a.validity_days,a.first_used_at,a.expires_at,a.bandwidth_limit_bytes,a.used_bytes,a.client_ip_limit,
		(SELECT COUNT(*) FROM devices d WHERE d.uuid=a.uuid),
		(SELECT COUNT(*) FROM active_sessions s WHERE s.uuid=a.uuid)
		FROM customer_accounts ca JOIN accounts a ON a.uuid=ca.account_uuid
		WHERE ca.customer_id=? ORDER BY ca.created_at DESC`,customerID)
	if err!=nil{writeJSON(w,500,map[string]string{"error":"Could not load VPN accounts"});return}
	defer rows.Close()
	result:=[]map[string]any{}
	for rows.Next(){
		var uuid,name,created string;var enabled bool;var deviceLimit,hwidLimit,peak,validity,clientIPLimit,devices,online int
		var firstUsed,expires sql.NullString;var bandwidth,used int64
		if err=rows.Scan(&uuid,&name,&enabled,&created,&deviceLimit,&hwidLimit,&peak,&validity,&firstUsed,&expires,&bandwidth,&used,&clientIPLimit,&devices,&online);err!=nil{writeJSON(w,500,map[string]string{"error":"Could not read VPN account"});return}
		var firstValue,expiresValue any;if firstUsed.Valid{firstValue=firstUsed.String};if expires.Valid{expiresValue=expires.String}
		result=append(result,map[string]any{"uuid":uuid,"name":name,"enabled":enabled,"createdAt":created,"deviceLimit":deviceLimit,"hwidLimit":hwidLimit,"peakDevices":peak,"validityDays":validity,"firstUsedAt":firstValue,"expiresAt":expiresValue,"bandwidthLimitBytes":bandwidth,"usedBytes":used,"clientIpLimit":clientIPLimit,"registeredDevices":devices,"onlineSessions":online})
	}
	if err=rows.Err();err!=nil{writeJSON(w,500,map[string]string{"error":"Could not read VPN accounts"});return}
	writeJSON(w,200,map[string]any{"accounts":result})
}

func (a *application) customerLogout(w http.ResponseWriter,r *http.Request) {
	if r.Method!=http.MethodPost { writeJSON(w,405,map[string]string{"error":"Method not allowed"});return }
	cookie,err:=r.Cookie(customerSessionCookie)
	if err==nil { _,_=a.db.Exec("DELETE FROM customer_sessions WHERE token_hash=?",tokenHash(cookie.Value)) }
	http.SetCookie(w,&http.Cookie{Name:customerSessionCookie,Value:"",Path:"/",MaxAge:-1,HttpOnly:true,Secure:true,SameSite:http.SameSiteLaxMode})
	writeJSON(w,200,map[string]bool{"ok":true})
}

func (a *application) adminLinkCustomerAccount(w http.ResponseWriter,r *http.Request) {
	if r.Method != http.MethodPost { writeJSON(w,405,map[string]string{"error":"Method not allowed"});return }
	if !a.requireAuth(w,r) { return }
	body,err:=readJSON(r)
	if err!=nil { writeJSON(w,400,map[string]string{"error":"Invalid request"});return }
	subject,_:=body["telegramId"].(string)
	uuid,_:=body["uuid"].(string)
	subject=strings.TrimSpace(subject)
	uuid=strings.ToLower(strings.TrimSpace(uuid))
	if subject=="" || len(subject)>128 || !uuidPattern.MatchString(uuid) {
		writeJSON(w,400,map[string]string{"error":"Valid telegramId and UUID are required"});return
	}

	tx,err:=a.db.Begin()
	if err!=nil { writeJSON(w,500,map[string]string{"error":"Database error"});return }
	defer tx.Rollback()
	var exists int
	if err=tx.QueryRow("SELECT 1 FROM accounts WHERE uuid=?",uuid).Scan(&exists);err!=nil {
		writeJSON(w,404,map[string]string{"error":"VPN account not found"});return
	}
	now:=utcNow()
	// Admins may assign an account before the customer completes their first Telegram login.
	// The placeholder is upgraded with the verified profile on first successful login.
	if _,err=tx.Exec(`INSERT INTO customers(telegram_sub,status,created_at,updated_at)
		VALUES(?,'active',?,?) ON CONFLICT(telegram_sub) DO NOTHING`,subject,now,now);err!=nil {
		writeJSON(w,500,map[string]string{"error":"Could not create customer record"});return
	}
	var customerID int64
	if err=tx.QueryRow("SELECT id FROM customers WHERE telegram_sub=?",subject).Scan(&customerID);err!=nil {
		writeJSON(w,500,map[string]string{"error":"Could not load customer"});return
	}
	if _,err=tx.Exec("INSERT INTO customer_accounts(customer_id,account_uuid,created_at) VALUES(?,?,?)",customerID,uuid,now);err!=nil {
		writeJSON(w,409,map[string]string{"error":"VPN account is already linked to a customer"});return
	}
	if err=tx.Commit();err!=nil { writeJSON(w,500,map[string]string{"error":"Could not save customer account link"});return }
	writeJSON(w,200,map[string]bool{"ok":true})
}

func (a *application) customerPortal(w http.ResponseWriter,r *http.Request) {
	if r.Method!=http.MethodGet { writeJSON(w,405,map[string]string{"error":"Method not allowed"});return }
	if r.URL.Path!="/portal" && r.URL.Path!="/portal/" { writeJSON(w,404,map[string]string{"error":"Not found"});return }
	raw,err:=os.ReadFile("/app/customer.html");if err!=nil{writeJSON(w,500,map[string]string{"error":"Customer portal unavailable"});return}
	w.Header().Set("Content-Type","text/html; charset=utf-8");w.Header().Set("Cache-Control","no-store");w.Header().Set("X-Frame-Options","DENY");w.WriteHeader(200);_,_=w.Write(raw)
}

