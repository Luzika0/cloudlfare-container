package main

import (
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
