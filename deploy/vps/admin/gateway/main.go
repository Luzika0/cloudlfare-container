package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
	_ "github.com/mattn/go-sqlite3"
)

const (
	flushThreshold int64 = 262144
	maxMessageSize       = 1048576
	monitorEvery         = 2 * time.Second
	cleanupEvery         = 60 * time.Second
)

var (
	database *sql.DB
	upstreamURL = env("VPN_WS_UPSTREAM", "ws://vpn:8080/ws")
	stateMu sync.Mutex
	states = map[string]*accountState{}
	sessionMu sync.RWMutex
	sessions = map[string]*vpnSession{}
	nextID atomic.Uint64
	writePool sync.Pool
	upgrader = websocket.Upgrader{
		ReadBufferSize: 4096, WriteBufferSize: 4096, WriteBufferPool: &writePool,
		EnableCompression: false,
		CheckOrigin: func(r *http.Request) bool { return true },
	}
	dialer = websocket.Dialer{
		HandshakeTimeout: 10 * time.Second,
		ReadBufferSize: 4096, WriteBufferSize: 4096, WriteBufferPool: &writePool,
		EnableCompression: false,

	}
)

type accountState struct {
	mu sync.Mutex
	flushMu sync.Mutex
	used int64
	pending int64
	flushing int64
	limit int64
}

type vpnSession struct {
	command atomic.Uint32
	id string
	uuid string
	fingerprint string
	connectedAt string
	expiresAt time.Time
	hasExpiry bool
	client *websocket.Conn
	upstream *websocket.Conn
	account *accountState
	closeOnce sync.Once
	closed atomic.Bool
}

func env(key, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(key)); value != "" { return value }
	return fallback
}

func openDatabase() error {
	dir := env("DATA_DIR", "/data")
	if err := os.MkdirAll(dir, 0750); err != nil { return err }
	path := filepath.Join(dir, "pncam.sqlite3")
	dsn := "file:" + path + "?_busy_timeout=10000&_journal_mode=WAL&_synchronous=NORMAL&_txlock=immediate"
	var err error
	database, err = sql.Open("sqlite3", dsn)
	if err != nil { return err }
	database.SetMaxOpenConns(8)
	database.SetMaxIdleConns(4)
	database.SetConnMaxLifetime(0)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err = database.PingContext(ctx); err != nil { return err }
	_, err = database.ExecContext(ctx,
		"CREATE INDEX IF NOT EXISTS idx_active_sessions_uuid_ip ON active_sessions(uuid, client_ip);"+
		"CREATE INDEX IF NOT EXISTS idx_disconnect_requests_created_at ON disconnect_requests(created_at)")
	return err
}

func getState(id string, used, limit int64) *accountState {
	stateMu.Lock()
	defer stateMu.Unlock()
	s := states[id]
	if s == nil {
		s = &accountState{used: used, limit: limit}
		states[id] = s
	} else {
		s.mu.Lock()
		s.limit = limit
		s.mu.Unlock()
	}
	return s
}

func parseTime(value string) (time.Time, error) {
	t, err := time.Parse(time.RFC3339Nano, value)
	if err == nil { return t, nil }
	return time.Parse("2006-01-02T15:04:05.999999Z07:00", value)
}

func utcText(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05.000000-07:00")
}

func deviceFingerprint(r *http.Request) string {
	raw := ""
	for _, key := range []string{"X-HWID", "X-Device-Fingerprint", "X-Device-ID"} {
		raw = strings.TrimSpace(r.Header.Get(key))
		if raw != "" { break }
	}
	if len(raw) < 8 { return "" }
	if len(raw) > 256 { raw = raw[:256] }
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func metadata(r *http.Request, key, fallback string, limit int) string {
	value := strings.TrimSpace(r.Header.Get(key))
	var b strings.Builder
	for _, ch := range value {
		if ch >= 32 && ch != 127 { b.WriteRune(ch) }
		if b.Len() >= limit { break }
	}
	if b.Len() == 0 { return fallback }
	return b.String()
}

func resolveIP(r *http.Request) string {
 host,_,err:=net.SplitHostPort(r.RemoteAddr)
 if err!=nil{return ""}
 peer:=net.ParseIP(host)
 if peer==nil{return ""}
 if peer.Equal(net.ParseIP(os.Getenv("TRUSTED_PROXY_IP"))) {
  values:=r.Header.Values("X-PNCAM-Client-IP")
  if len(values)!=1{return ""}
  peer=net.ParseIP(values[0])
  if peer==nil{return ""}
 }
 return peer.String()
}

type admission struct {
	state *accountState
	reason string
	connectedAt string
	expiresAt string
}

func admit(id, fp, ip, sessionID string, r *http.Request) (admission, error) {
	tx, err := database.Begin()
	if err != nil { return admission{}, err }
	defer tx.Rollback()

	var enabled, deviceLimit, hwidLimit, validityDays, ipLimit int
	var firstUsed, expires sql.NullString
	var quota, used sql.NullInt64
	err = tx.QueryRow(
		"SELECT enabled,device_limit,hwid_limit,validity_days,first_used_at,expires_at,client_ip_limit,bandwidth_limit_bytes,used_bytes FROM accounts WHERE uuid=?",
		id).Scan(&enabled,&deviceLimit,&hwidLimit,&validityDays,&firstUsed,&expires,&ipLimit,&quota,&used)
	if errors.Is(err, sql.ErrNoRows) { return admission{reason:"Account disabled or not found"},nil }
	if err != nil { return admission{},err }
	if enabled == 0 { return admission{reason:"Account disabled or not found"},nil }

	now := time.Now().UTC()
	nowText := utcText(now)
	if expires.Valid && expires.String != "" {
		expiry, parseErr := parseTime(expires.String)
		if parseErr != nil { return admission{reason:"Account expiry is invalid"},nil }
		if !expiry.After(now) { return admission{reason:"Account expired"},nil }
	}
	var active int
	if err = tx.QueryRow("SELECT COUNT(*) FROM active_sessions WHERE uuid=?",id).Scan(&active); err != nil { return admission{},err }
	if active >= deviceLimit { return admission{reason:"Simultaneous connection limit reached"},nil }
	if ipLimit > 0 && ip == "" { return admission{reason:"Unable to determine client IP; connection rejected"},nil }
	if ipLimit > 0 {
		rows, qerr := tx.Query("SELECT DISTINCT client_ip FROM active_sessions WHERE uuid=? AND client_ip<>''",id)
		if qerr != nil { return admission{},qerr }
		ips := make(map[string]struct{})
		for rows.Next() {
			var value string
			if qerr = rows.Scan(&value); qerr != nil { rows.Close(); return admission{},qerr }
			ips[value] = struct{}{}
		}
		qerr = rows.Err()
		rows.Close()
		if qerr != nil { return admission{},qerr }
		if _, ok := ips[ip]; !ok && len(ips) >= ipLimit {
			return admission{reason:"Client IP limit reached; retry after another IP disconnects"},nil
		}
	}

	usedBytes, quotaBytes := int64(0), int64(0)
	if used.Valid { usedBytes = used.Int64 }
	if quota.Valid { quotaBytes = quota.Int64 }
	st := getState(id,usedBytes,quotaBytes)
	st.mu.Lock()
	if st.limit > 0 && st.used+st.pending+st.flushing >= st.limit {
		st.mu.Unlock()
		return admission{reason:"Bandwidth quota reached"},nil
	}
	st.mu.Unlock()

	if fp != "" {
		var banned int
		err = tx.QueryRow("SELECT 1 FROM device_bans WHERE uuid=? AND fingerprint=?",id,fp).Scan(&banned)
		if err == nil { return admission{reason:"Device is banned"},nil }
		if err != sql.ErrNoRows { return admission{},err }
		var known, count int
		if err = tx.QueryRow("SELECT COUNT(*) FROM devices WHERE uuid=? AND fingerprint=?",id,fp).Scan(&known); err != nil { return admission{},err }
		if err = tx.QueryRow("SELECT COUNT(*) FROM devices WHERE uuid=?",id).Scan(&count); err != nil { return admission{},err }
		if known == 0 && hwidLimit > 0 && count >= hwidLimit {
			return admission{reason:"Registered HWID limit reached"},nil
		}
		model := metadata(r,"X-Device-Model",metadata(r,"X-Device-Name","Unknown device",80),80)
		osName := metadata(r,"X-Device-OS",metadata(r,"X-OS","Unknown OS",80),80)
		client := metadata(r,"X-Client-Name","",60)
		if version := strings.TrimSpace(r.Header.Get("X-Client-Version")); version != "" {
			client += "/" + metadata(r,"X-Client-Version","",40)
		}
		if client == "" { client = metadata(r,"User-Agent","Unknown client",120) }
		_,err = tx.Exec(
			"INSERT INTO devices(uuid,fingerprint,model,os,client,first_seen,last_seen,last_ip) VALUES(?,?,?,?,?,?,?,?) "+
			"ON CONFLICT(uuid,fingerprint) DO UPDATE SET model=excluded.model,os=excluded.os,client=excluded.client,last_seen=excluded.last_seen,last_ip=excluded.last_ip",
			id,fp,model,osName,client,nowText,nowText,ip)
		if err != nil { return admission{},err }
		count++
		_,err = tx.Exec("UPDATE accounts SET peak_devices=MAX(peak_devices,?) WHERE uuid=?",count,id)
		if err != nil { return admission{},err }
	}
	expiryText := ""
	if expires.Valid { expiryText = expires.String }
	if !firstUsed.Valid || firstUsed.String == "" {
		expiryValue := any(nil)
		if expires.Valid { expiryValue = expires.String }
		if validityDays > 0 && !expires.Valid {
			expiryText = now.Add(time.Duration(validityDays)*24*time.Hour).Format("2006-01-02T15:04:05.999999999-07:00")
			expiryValue = expiryText
		}
		_,err = tx.Exec("UPDATE accounts SET first_used_at=?,expires_at=? WHERE uuid=?",nowText,expiryValue,id)
		if err != nil { return admission{},err }
	}
	_,err = tx.Exec("INSERT INTO active_sessions(session_id,uuid,fingerprint,connected_at,client_ip) VALUES(?,?,?,?,?)",
		sessionID,id,fp,nowText,ip)
	if err != nil { return admission{},err }
	if err = tx.Commit(); err != nil { return admission{},err }
	return admission{state:st,connectedAt:nowText,expiresAt:expiryText},nil
}

func flushTraffic(id string, st *accountState) error {
	st.flushMu.Lock()
	defer st.flushMu.Unlock()

	st.mu.Lock()
	amount := st.pending
	if amount <= 0 {
		st.mu.Unlock()
		return nil
	}
	st.pending -= amount
	st.flushing += amount
	st.mu.Unlock()

	_,err := database.Exec("UPDATE accounts SET used_bytes=used_bytes+? WHERE uuid=?",amount,id)
	st.mu.Lock()
	st.flushing -= amount
	if err != nil {
		// Keep failed bytes in the pending counter so a later flush can retry.
		st.pending += amount
		st.mu.Unlock()
		return err
	}
	st.used += amount
	st.mu.Unlock()
	return nil
}

func accountBytes(s *vpnSession, amount int) bool {
	if amount <= 0 { return true }
	if s.hasExpiry && !time.Now().Before(s.expiresAt) { return false }
	st := s.account
	n := int64(amount)
	st.mu.Lock()
	st.pending += n
	reachedQuota := st.limit > 0 && st.used+st.pending+st.flushing >= st.limit
	shouldFlush := st.pending >= flushThreshold
	st.mu.Unlock()

	if reachedQuota {
		if err := flushTraffic(s.uuid,st); err != nil {
			log.Printf("quota accounting write failed for %s: %v",s.uuid,err)
		}
		return false
	}
	if shouldFlush {
		if err := flushTraffic(s.uuid,st); err != nil {
			log.Printf("traffic accounting write failed for %s: %v",s.uuid,err)
		}
	}
	return true
}

func (s *vpnSession) close(code int, reason string) {
	s.closeOnce.Do(func() {
		s.closed.Store(true)
		deadline := time.Now().Add(time.Second)
		message := websocket.FormatCloseMessage(code,reason)
		_ = s.client.WriteControl(websocket.CloseMessage,message,deadline)
		_ = s.upstream.WriteControl(websocket.CloseMessage,message,deadline)
		_ = s.client.Close()
		_ = s.upstream.Close()
	})
}

func configureConn(c *websocket.Conn) {
	c.SetReadLimit(maxMessageSize)
	_ = c.SetReadDeadline(time.Now().Add(60*time.Second))
	c.SetPongHandler(func(string) error {
		return c.SetReadDeadline(time.Now().Add(60*time.Second))
	})
}

func pingLoop(c *websocket.Conn, done <-chan struct{}) {
	ticker := time.NewTicker(20*time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-done: return
		case <-ticker.C:
			if err := c.WriteControl(websocket.PingMessage,nil,time.Now().Add(5*time.Second)); err != nil { return }
		}
	}
}

func vlessUUID(payload []byte) (string,bool) {
	if len(payload) < 17 || payload[0] != 0 { return "",false }
	b := payload[1:17]
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		uint32(b[0])<<24|uint32(b[1])<<16|uint32(b[2])<<8|uint32(b[3]),
		uint16(b[4])<<8|uint16(b[5]),uint16(b[6])<<8|uint16(b[7]),
		uint16(b[8])<<8|uint16(b[9]),
		uint64(b[10])<<40|uint64(b[11])<<32|uint64(b[12])<<24|uint64(b[13])<<16|uint64(b[14])<<8|uint64(b[15])),true
}

func engineHeaders() http.Header {
    if host:=env("VPN_WS_HOST","");host!="" {return http.Header{"Host":[]string{host}}}
    return nil
}

func relay(w http.ResponseWriter, r *http.Request) {
	client,err := upgrader.Upgrade(w,r,nil)
	if err != nil { return }
	configureConn(client)
	messageType,first,err := client.ReadMessage()
	if err != nil { _ = client.Close(); return }
	if messageType != websocket.BinaryMessage { _ = client.WriteControl(websocket.CloseMessage,websocket.FormatCloseMessage(1008,"Binary VLESS data required"),time.Now().Add(time.Second)); _ = client.Close(); return }
	for len(first) < 17 {
		mt,chunk,readErr := client.ReadMessage()
		if readErr != nil { _ = client.Close(); return }
		if mt != websocket.BinaryMessage { _ = client.Close(); return }
		first = append(first,chunk...)
		if len(first) > maxMessageSize { _ = client.Close(); return }
	}
	id,ok := vlessUUID(first)
	if !ok { _ = client.Close(); return }
	fp,ip := deviceFingerprint(r),resolveIP(r)
	sessionID := fmt.Sprintf("%d-%d",time.Now().UnixNano(),nextID.Add(1))
	admitted,err := admit(id,fp,ip,sessionID,r)
	if err != nil { log.Printf("admission failed: %v",err); _ = client.Close(); return }
	if admitted.reason != "" {
		_ = client.WriteControl(websocket.CloseMessage,websocket.FormatCloseMessage(1013,admitted.reason),time.Now().Add(time.Second))
		_ = client.Close()
		return
	}
	// Only replace the authenticated UUID, retaining the customer identity for accounting.
	copy(first[1:17],engineID)
	upstream,_,err := dialer.Dial(upstreamURL,engineHeaders())
	if err != nil {
		log.Printf("upstream WebSocket connect failed: %v",err)
		_,_ = database.Exec("DELETE FROM active_sessions WHERE session_id=?",sessionID)
		_ = client.Close()
		return
	}
	configureConn(upstream)
	s := &vpnSession{id:sessionID,uuid:id,fingerprint:fp,connectedAt:admitted.connectedAt,
		client:client,upstream:upstream,account:admitted.state}
	s.command.Store(command(first))
    // Header and command may arrive in distinct WebSocket messages.
    var prefix []byte
    if s.command.Load()==0 {prefix=append(prefix,first[:min(len(first),274)]...)}
	if admitted.expiresAt != "" {
		s.expiresAt,err = parseTime(admitted.expiresAt)
		if err == nil { s.hasExpiry = true }
	}
	sessionMu.Lock()
	sessions[sessionID] = s
	sessionMu.Unlock()
	defer func() {
		sessionMu.Lock()
		delete(sessions,sessionID)
		sessionMu.Unlock()
		_,_ = database.Exec("DELETE FROM active_sessions WHERE session_id=?",sessionID)
		if flushErr := flushTraffic(id,s.account); flushErr != nil { log.Printf("final traffic flush failed for %s: %v",id,flushErr) }
		_ = client.Close()
		_ = upstream.Close()
	}()

	done := make(chan struct{})
	go pingLoop(client,done)
	go pingLoop(upstream,done)
	defer close(done)
	if !accountBytes(s,len(first)) {
		s.close(4004,"Bandwidth quota reached or account expired")
		return
	}
	if err = upstream.WriteMessage(websocket.BinaryMessage,first); err != nil { return }

	upload.Add(uint64(len(first)))
	errs := make(chan error,2)
	forward := func(dst,src *websocket.Conn) {
		for {
			mt,payload,readErr := src.ReadMessage()
			if readErr != nil { errs <- readErr; return }
			if mt != websocket.BinaryMessage && mt != websocket.TextMessage { continue }
			if !accountBytes(s,len(payload)) {
				s.close(4004,"Bandwidth quota reached or account expired")
				errs <- errors.New("account quota or expiry reached")
				return
			}
			if writeErr := dst.WriteMessage(mt,payload); writeErr != nil { errs <- writeErr; return }
			if src==client{
                if len(prefix)>0 {
                    prefix=append(prefix,payload[:min(len(payload),274-len(prefix))]...)
                    s.command.Store(command(prefix))
                    if s.command.Load()!=0||len(prefix)==274{prefix=nil}
                }
                upload.Add(uint64(len(payload)))
            }else{download.Add(uint64(len(payload)))}
		}
	}
	go forward(upstream,client)
	go forward(client,upstream)
	<-errs
	s.close(1000,"Connection closed")
}

func monitor() {
	ticker := time.NewTicker(monitorEvery)
	defer ticker.Stop()
	nextCleanup := time.Now().Add(cleanupEvery)
	for range ticker.C {
		now := time.Now().UTC()
		rows,err := database.Query("SELECT id,uuid,fingerprint,created_at FROM disconnect_requests")
		if err != nil { log.Printf("disconnect monitor query failed: %v",err); continue }
		type request struct { id int64; uuid,fp,created string }
		var requests []request
		for rows.Next() {
			var q request
			if rows.Scan(&q.id,&q.uuid,&q.fp,&q.created)==nil { requests=append(requests,q) }
		}
		_ = rows.Close()
		expiredRows,err := database.Query("SELECT uuid FROM accounts WHERE expires_at IS NOT NULL AND expires_at<=?",utcText(now))
		expired := map[string]bool{}
		if err == nil {
			for expiredRows.Next() { var id string; if expiredRows.Scan(&id)==nil { expired[id]=true } }
			_ = expiredRows.Close()
		}
		sessionMu.RLock()
		snapshot := make([]*vpnSession,0,len(sessions))
		for _,s := range sessions { snapshot=append(snapshot,s) }
		sessionMu.RUnlock()
		for _,s := range snapshot {
			if expired[s.uuid] || (s.hasExpiry && !now.Before(s.expiresAt)) {
				s.close(4003,"Account expired")
			}
		}
		for _,q := range requests {
			created,parseErr := parseTime(q.created)
			if parseErr != nil || now.Sub(created) < 1500*time.Millisecond { continue }
			for _,s := range snapshot {
				sessionStart,_ := parseTime(s.connectedAt)
				if s.uuid==q.uuid && !created.Before(sessionStart) && (q.fp=="" || q.fp==s.fingerprint) {
					s.close(4002,"Disconnected by administrator")
				}
			}
			_,_ = database.Exec("DELETE FROM disconnect_requests WHERE id=?",q.id)
		}
		if time.Now().After(nextCleanup) {
			_,_ = database.Exec("DELETE FROM disconnect_requests WHERE datetime(created_at) < datetime('now','-120 seconds')")
			nextCleanup=time.Now().Add(cleanupEvery)
		}
		// Multiple sessions can share one account. Flush each account once,
		// rather than repeatedly locking the same counter for every session.
		accountStates := make(map[string]*accountState)
		for _,s := range snapshot { accountStates[s.uuid] = s.account }
		for id,st := range accountStates {
			st.mu.Lock()
			due := st.pending >= flushThreshold
			st.mu.Unlock()
			if due {
				if err := flushTraffic(id,st); err != nil { log.Printf("periodic traffic flush failed: %v",err) }
			}
		}
	}
}

var engineID []byte
func main() {
 if file:=env("ENGINE_UUID_FILE","");file!=""{
  raw,e:=os.ReadFile(file)
  if e!=nil{log.Fatal("cannot read engine UUID")}
  engineID,e=hex.DecodeString(strings.ReplaceAll(string(raw),"-",""))
  if e!=nil||len(engineID)!=16{log.Fatal("invalid engine credential")}
 }
	if err := openDatabase(); err != nil { log.Fatalf("open gateway database: %v",err) }
	defer database.Close()
	if _,err := database.Exec("DELETE FROM active_sessions; DELETE FROM disconnect_requests WHERE datetime(created_at) < datetime('now','-2 minutes')"); err != nil {
		log.Fatalf("initialize gateway: %v",err)
	}
	go monitor()
	go reportMetrics()
	mux := http.NewServeMux()
	mux.HandleFunc("/ws",relay)
	addr := env("GATEWAY_ADDR","0.0.0.0:8082")
	server := &http.Server{Addr:addr,Handler:mux,ReadHeaderTimeout:10*time.Second}
	go func() {
		signals := make(chan os.Signal,1)
		signal.Notify(signals,syscall.SIGTERM,syscall.SIGINT)
		<-signals
		ctx,cancel := context.WithTimeout(context.Background(),5*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
	}()
	log.Printf("Go VLESS WebSocket gateway listening on %s; upstream=%s",addr,upstreamURL)
	if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed { log.Fatal(err) }
}

