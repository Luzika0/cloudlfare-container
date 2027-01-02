package main

import (
	"bytes"
	"io"
	"testing/iotest"
	"database/sql"
	"fmt"
	"strings"
	"net/http/httptest"
	"testing"
	"time"
)

func TestVLESSUUIDParsing(t *testing.T) {
	payload := []byte{0x00, 0x00,0x00,0x00,0x00, 0x00,0x00, 0x40,0x00, 0x80,0x00, 0x00,0x00,0x00,0x00,0x00,0x01}
	got,ok := vlessUUID(payload)
	if !ok { t.Fatal("expected a valid VLESS header") }
	if want := "00000000-0000-4000-8000-000000000001"; got != want { t.Fatalf("UUID = %s, want %s",got,want) }
	if _,ok = vlessUUID([]byte{0}); ok { t.Fatal("short header must be rejected") }
	if _,ok = vlessUUID(append([]byte{1},payload[1:]...)); ok { t.Fatal("unsupported VLESS version must be rejected") }
}

func TestParseTimeAcceptsPythonSQLiteTimestamp(t *testing.T) {
	got,err := parseTime("2026-12-18T12:34:56.123456+00:00")
	if err != nil { t.Fatal(err) }
	if got.UTC().Format(time.RFC3339) != "2026-12-18T12:34:56Z" { t.Fatalf("unexpected parsed time: %s",got) }
}

func TestFingerprintMatchesHeaderContract(t *testing.T) {
	r := httptest.NewRequest("GET","http://example.test/ws",nil)
	r.Header.Set("X-HWID","device-identifier-123")
	got := deviceFingerprint(r)
	if len(got) != 64 { t.Fatalf("fingerprint length = %d, want 64",len(got)) }
	r.Header.Set("X-HWID","short")
	if got := deviceFingerprint(r); got != "" { t.Fatalf("short fingerprint = %q, want empty",got) }
}

func TestQuotaBoundaryIsEnforcedAndPersisted(t *testing.T) {
	oldDB := database
	testDB, err := sql.Open("sqlite3", ":memory:")
	if err != nil { t.Fatal(err) }
	testDB.SetMaxOpenConns(1)
	if _,err = testDB.Exec("CREATE TABLE accounts(uuid TEXT PRIMARY KEY, used_bytes INTEGER NOT NULL); INSERT INTO accounts(uuid,used_bytes) VALUES('quota-test',95)"); err != nil {
		t.Fatal(err)
	}
	database = testDB
	defer func() { database = oldDB; _ = testDB.Close() }()

	state := &accountState{used:95,limit:100}
	session := &vpnSession{uuid:"quota-test",account:state}
	if accountBytes(session,5) { t.Fatal("message at the quota boundary must be rejected") }
	var used int64
	if err = testDB.QueryRow("SELECT used_bytes FROM accounts WHERE uuid='quota-test'").Scan(&used); err != nil { t.Fatal(err) }
	if used != 100 { t.Fatalf("persisted usage = %d, want 100",used) }
}

func TestIPSlotAdmissionKeepsExistingPolicy(t *testing.T) {
	db, err := sql.Open("sqlite3", ":memory:")
	if err != nil { t.Fatal(err) }
	defer db.Close()
	db.SetMaxOpenConns(1)
	_, err = db.Exec(`CREATE TABLE active_sessions(uuid TEXT, client_ip TEXT);
		CREATE INDEX idx_active_sessions_uuid_ip ON active_sessions(uuid, client_ip);
		INSERT INTO active_sessions VALUES
		('test','192.0.2.1'),('test','192.0.2.1'),('test','2001:db8::1'),('test',''),
		('other','192.0.2.9');`)
	if err != nil { t.Fatal(err) }
	tx, err := db.Begin()
	if err != nil { t.Fatal(err) }
	defer tx.Rollback()
	cases := []struct{id, ip string; limit int; want bool}{
		{"test","192.0.2.1",1,true}, // same IP may reconnect even above the limit
		{"test","2001:db8::1",2,true},
		{"test","192.0.2.2",2,false},
		{"test","192.0.2.2",3,true}, // duplicate & blank entries do not count
		{"test","192.0.2.9",2,false}, // other accounts do not share slots
		{"new","192.0.2.9",1,true},
	}
	for _, tc := range cases {
		got, err := hasIPSlot(tx,tc.id,tc.ip,tc.limit)
		if err != nil || got != tc.want { t.Errorf("hasIPSlot(%q,%q,%d)=%v, %v; want %v",tc.id,tc.ip,tc.limit,got,err,tc.want) }
	}
}

func TestAdmissionLimitsPublicIPsNotConnections(t *testing.T) {
	oldDB := database
	db, err := sql.Open("sqlite3", ":memory:")
	if err != nil { t.Fatal(err) }
	db.SetMaxOpenConns(1)
	database = db
	const id = "ip-only-test"
	defer func() {
		database = oldDB
		stateMu.Lock()
		delete(states,id)
		stateMu.Unlock()
		_ = db.Close()
	}()
	_,err = db.Exec(`CREATE TABLE accounts(
		uuid TEXT PRIMARY KEY, enabled INTEGER, device_limit INTEGER,
		hwid_limit INTEGER, validity_days INTEGER, first_used_at TEXT,
		expires_at TEXT, client_ip_limit INTEGER, bandwidth_limit_bytes INTEGER, used_bytes INTEGER);
		CREATE TABLE active_sessions(session_id TEXT PRIMARY KEY, uuid TEXT, fingerprint TEXT, connected_at TEXT, client_ip TEXT);
		CREATE INDEX idx_active_sessions_uuid_ip ON active_sessions(uuid,client_ip);
		INSERT INTO accounts VALUES('ip-only-test',1,1,0,0,NULL,NULL,1,0,0);`)
	if err != nil { t.Fatal(err) }
	request := httptest.NewRequest("GET","http://example.test/ws",nil)
	accept := func(ip,session string) {
		t.Helper()
		got,err := admit(id,"",ip,session,request)
		if err != nil || got.reason != "" || got.state == nil { t.Fatalf("admit %s: %v, %v",session,got.reason,err) }
	}
	// The stored legacy connection limit is 1, but all 100 sessions from the
	// same public IP must share just one IP slot.
	for i:=0;i<100;i++ { accept("192.0.2.1",fmt.Sprintf("session-%d",i)) }
	for _, ip := range []string{"192.0.2.2",""} {
		got,err := admit(id,"",ip,"rejected",request)
		if err != nil || !strings.Contains(strings.ToLower(got.reason),"client ip") { t.Fatalf("expected IP rejection for %q, got %q, %v",ip,got.reason,err) }
	}
	if _,err=db.Exec("DELETE FROM active_sessions WHERE session_id <> 'session-99'"); err != nil { t.Fatal(err) }
	got,err := admit(id,"","192.0.2.2","still-rejected",request)
	if err != nil || !strings.Contains(got.reason,"IP limit") { t.Fatalf("IP slot released too early: %v, %v",got.reason,err) }
	if _,err=db.Exec("DELETE FROM active_sessions"); err != nil { t.Fatal(err) }
	accept("192.0.2.2","new-ip")
	if _,err=db.Exec("UPDATE accounts SET client_ip_limit=0 WHERE uuid=?",id); err != nil { t.Fatal(err) }
	accept("192.0.2.3","unlimited-ip")
}

func TestForwardPayload(t *testing.T) {
	s := &vpnSession{account: &accountState{}}
	var total int64
	for _, size := range []int{0, 16384, 70000, 1, 4097} {
		data := bytes.Repeat([]byte{byte(size)}, size)
		calls := 0
		err := forwardPayload(s, iotest.OneByteReader(bytes.NewReader(data)), 2, func(mt int, got []byte) error {
			calls++
			if mt != 2 || !bytes.Equal(got, data) { t.Fatal("message changed") }
			return nil
		})
		total += int64(size)
		if err != nil || calls != 1 || s.account.pending != total { t.Fatalf("size %d: %v, writes %d, bytes %d", size, err, calls, s.account.pending) }
	}
	err := forwardPayload(s, io.MultiReader(strings.NewReader("partial"), iotest.ErrReader(io.ErrUnexpectedEOF)), 2, func(int, []byte) error {
		t.Fatal("partial data forwarded")
		return nil
	})
	if err != io.ErrUnexpectedEOF || s.account.pending != total { t.Fatal("partial read accounting") }
}

func BenchmarkRelayPayload(b *testing.B) {
	for _, size := range []int{1024, 16384, 32768} {
		for _, pooled := range []bool{false, true} {
			b.Run(fmt.Sprintf("bytes=%d/pooled=%t", size, pooled), func(b *testing.B) {
				data := make([]byte, size)
				s := &vpnSession{account: &accountState{}}
				write := func(_ int, p []byte) error {
					if len(p) != size { b.Fatal("wrong length") }
					return nil
				}
				b.ReportAllocs()
				b.SetBytes(int64(size))
				b.ResetTimer()
				for i := 0; i < b.N; i++ {
					s.account.pending = 0
					r := struct{ io.Reader }{bytes.NewReader(data)}
					if pooled {
						if err := forwardPayload(s, r, 2, write); err != nil { b.Fatal(err) }
					} else {
						p, err := io.ReadAll(r)
						if err != nil || !accountBytes(s, len(p)) || write(2, p) != nil { b.Fatal("read failed") }
					}
				}
			})
		}
	}
}

func TestBatchRollbackRetryAndConcurrentTraffic(t *testing.T) {
	oldDB, oldStates := database, states
	db, err := sql.Open("sqlite3", ":memory:")
	if err != nil { t.Fatal(err) }
	db.SetMaxOpenConns(1)
	database, states = db, make(map[string]*accountState)
	defer func(){ database, states = oldDB, oldStates; db.Close() }()
	_,err = db.Exec(`CREATE TABLE accounts(uuid TEXT PRIMARY KEY, used_bytes INTEGER);
		INSERT INTO accounts VALUES('a',0),('b',0);
		CREATE TRIGGER reject_write BEFORE UPDATE ON accounts WHEN NEW.uuid='b'
		BEGIN SELECT RAISE(ABORT,'simulated storage failure'); END;`)
	if err != nil { t.Fatal(err) }
	for _, id := range []string{"a","b"} {
		st := getState(id,0,0)
		if !accountBytes(&vpnSession{uuid:id,account:st},int(flushThreshold)) { t.Fatal("unexpected rejection") }
		if st.pending != flushThreshold { t.Fatal("threshold wrote synchronously") }
	}
	if flushBatch(flushThreshold,false) == nil { t.Fatal("expected rollback") }
	for _, st := range states {
		if st.pending != flushThreshold || st.used != 0 || st.flushing != 0 { t.Fatal("lost bytes") }
	}
	if _,err = db.Exec("DROP TRIGGER reject_write"); err != nil { t.Fatal(err) }
	s := &vpnSession{uuid:"a",account:states["a"]}
	done := make(chan bool,8)
	for i:=0; i<8; i++ {
		go func(){
			for n:=0; n<512; n++ { accountBytes(s,4096) }
			done <- true
		}()
	}
	for i:=0; i<8; i++ {
		if err := flushBatch(1,false); err != nil { t.Error(err) }
		<-done
	}
	if err = flushBatch(1,true); err != nil { t.Fatal(err) }
	if err = flushTraffic("a",s.account); err != nil { t.Fatal(err) }
	var total int64
	if err = db.QueryRow("SELECT SUM(used_bytes) FROM accounts").Scan(&total); err != nil || total != 2*flushThreshold+8*512*4096 { t.Fatal(total,err) }
}
