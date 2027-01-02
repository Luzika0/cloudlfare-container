package main

import (
	"database/sql"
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

func TestTrustedPeer(t *testing.T) {
 t.Setenv("TRUSTED_PROXY_IP","172.20.0.54")
 r:=httptest.NewRequest("GET","/ws",nil)
 for _,k:=range []string{"CF-Connecting-IP","X-Real-IP","X-Forwarded-For","X-PNCAM-Client-IP"} { r.Header.Set(k,"203.0.113.3") }
 r.RemoteAddr="[::ffff:192.0.2.2]:1000"
 if got:=resolveIP(r);got!="192.0.2.2"{t.Fatal(got)}
 r.RemoteAddr="172.20.0.54:123"
 if got:=resolveIP(r);got!="203.0.113.3"{t.Fatal(got)}
 r.Header.Add("X-PNCAM-Client-IP","203.0.113.4")
 if resolveIP(r)!=""{t.Fatal("ambiguous proxy header")}
}

func TestLinuxHostCounters(t *testing.T) {
 total,idle,ok:=hostCPU("/proc")
 if !ok || total<=idle{t.Fatalf("invalid CPU accounting %d %d",total,idle)}
 m:=map[string]any{}
 hostStats("/proc",m)
 if m["ramPct"]==nil||m["uptimeSec"]==nil{t.Fatal(m)}
}
