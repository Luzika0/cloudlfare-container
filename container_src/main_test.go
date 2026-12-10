package main

import (
	"bufio"
	"bytes"
	"encoding/hex"
	"testing"
)

const testUUID = "de305d54-75b4-431b-adb2-eb6b9e546014"

func TestParseAndNormalizeUUID(t *testing.T) {
	got, err := parseUUID(testUUID)
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(got) != "de305d5475b4431badb2eb6b9e546014" {
		t.Fatalf("unexpected UUID bytes: %x", got)
	}
	normalized, err := normalizeUUID(hex.EncodeToString(got))
	if err != nil {
		t.Fatal(err)
	}
	if normalized != testUUID {
		t.Fatalf("got normalized UUID %q", normalized)
	}
	if _, err := parseUUID("not-a-uuid"); err == nil {
		t.Fatal("expected invalid UUID to be rejected")
	}
}

func makeVLESSHeader(uuid string, command byte) []byte {
	id, _ := parseUUID(uuid)
	header := []byte{0}
	header = append(header, id...)
	header = append(header, 0, command, 1, 0xbb, 2, byte(len("example.com")))
	header = append(header, []byte("example.com")...)
	return header
}

func TestReadVLESSRequestTCPAndEarlyPayload(t *testing.T) {
	header := makeVLESSHeader(testUUID, 1)
	header = append(header, []byte("early-data")...)
	reader := bufio.NewReader(bytes.NewReader(header))
	request, err := readVLESSRequest(reader)
	if err != nil {
		t.Fatal(err)
	}
	if request.host != "example.com" || request.port != 443 || request.version != 0 || request.command != 1 {
		t.Fatalf("unexpected request: %+v", request)
	}
	if request.uuid != testUUID {
		t.Fatalf("unexpected UUID: %q", request.uuid)
	}
	payload := make([]byte, len("early-data"))
	if _, err := reader.Read(payload); err != nil {
		t.Fatal(err)
	}
	if string(payload) != "early-data" {
		t.Fatalf("early payload was not preserved: %q", payload)
	}
}

func TestReadVLESSRequestUDP(t *testing.T) {
	request, err := readVLESSRequest(bufio.NewReader(bytes.NewReader(makeVLESSHeader(testUUID, 2))))
	if err != nil {
		t.Fatal(err)
	}
	if request.command != 2 || request.uuid != testUUID {
		t.Fatalf("unexpected UDP request: %+v", request)
	}
}

func TestReadVLESSRequestRejectsUnsupportedCommand(t *testing.T) {
	if _, err := readVLESSRequest(bufio.NewReader(bytes.NewReader(makeVLESSHeader(testUUID, 3)))); err == nil {
		t.Fatal("expected unsupported command to be rejected")
	}
}

func TestAccountDeviceLimitAndDisabledAccount(t *testing.T) {
	state, err := newServerState("test-control-token")
	if err != nil {
		t.Fatal(err)
	}
	if err := state.applyConfig([]accountConfig{{
		ID: "user-1", Name: "Test", UUID: testUUID, Enabled: true, MaxDevices: 1,
	}}); err != nil {
		t.Fatal(err)
	}
	user, err := state.acquire(testUUID)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := state.acquire(testUUID); err == nil {
		t.Fatal("expected second simultaneous connection to hit device limit")
	}
	state.release(user)
	if _, err := state.acquire(testUUID); err != nil {
		t.Fatalf("expected connection after release: %v", err)
	}
	if err := state.applyConfig([]accountConfig{{
		ID: "user-1", Name: "Test", UUID: testUUID, Enabled: false, MaxDevices: 1,
	}}); err != nil {
		t.Fatal(err)
	}
	if _, err := state.acquire(testUUID); err == nil {
		t.Fatal("expected disabled account to be rejected")
	}
}

func TestApplyConfigRejectsDuplicateUUID(t *testing.T) {
	state, err := newServerState("test-control-token")
	if err != nil {
		t.Fatal(err)
	}
	err = state.applyConfig([]accountConfig{
		{ID: "1", Name: "one", UUID: testUUID, Enabled: true, MaxDevices: 1},
		{ID: "2", Name: "two", UUID: testUUID, Enabled: true, MaxDevices: 1},
	})
	if err == nil {
		t.Fatal("expected duplicate UUID to be rejected")
	}
}
