package main

import (
	"bufio"
	"bytes"
	"encoding/hex"
	"testing"
)

func TestParseUUID(t *testing.T) {
	const id = "de305d54-75b4-431b-adb2-eb6b9e546014"
	got, err := parseUUID(id)
	if err != nil {
		t.Fatal(err)
	}
	if hex.EncodeToString(got) != "de305d5475b4431badb2eb6b9e546014" {
		t.Fatalf("unexpected UUID bytes: %x", got)
	}
	if _, err := parseUUID("not-a-uuid"); err == nil {
		t.Fatal("expected invalid UUID to be rejected")
	}
}

func TestReadVLESSRequestDomain(t *testing.T) {
	uuid, _ := parseUUID("de305d54-75b4-431b-adb2-eb6b9e546014")
	// Version, UUID, addon length, TCP command, port 443, domain address, then early payload.
	header := []byte{0}
	header = append(header, uuid...)
	header = append(header, 0, 1, 1, 0xbb, 2, byte(len("example.com")))
	header = append(header, []byte("example.com")...)
	header = append(header, []byte("early-data")...)

	reader := bufio.NewReader(bytes.NewReader(header))
	request, err := readVLESSRequest(reader, uuid)
	if err != nil {
		t.Fatal(err)
	}
	if request.host != "example.com" || request.port != 443 || request.version != 0 {
		t.Fatalf("unexpected request: %+v", request)
	}
	payload := make([]byte, len("early-data"))
	if _, err := reader.Read(payload); err != nil {
		t.Fatal(err)
	}
	if string(payload) != "early-data" {
		t.Fatalf("early payload was not preserved: %q", payload)
	}
}

func TestReadVLESSRequestRejectsWrongUUID(t *testing.T) {
	expected, _ := parseUUID("de305d54-75b4-431b-adb2-eb6b9e546014")
	other, _ := parseUUID("00000000-0000-0000-0000-000000000001")
	header := append([]byte{0}, other...)
	header = append(header, 0, 1, 1, 0xbb, 2, 11)
	header = append(header, []byte("example.com")...)

	if _, err := readVLESSRequest(bufio.NewReader(bytes.NewReader(header)), expected); err == nil {
		t.Fatal("expected wrong UUID to be rejected")
	}
}


func TestReadVLESSRequestUDPCommand(t *testing.T) {
	uuid, _ := parseUUID("de305d54-75b4-431b-adb2-eb6b9e546014")
	// Version, UUID, addon length, UDP command, port 53, IPv4 8.8.8.8.
	header := []byte{0}
	header = append(header, uuid...)
	header = append(header, 0, 2, 0, 53, 1, 8, 8, 8, 8)
	request, err := readVLESSRequest(bufio.NewReader(bytes.NewReader(header)), uuid)
	if err != nil {
		t.Fatal(err)
	}
	if request.command != 2 || request.host != "8.8.8.8" || request.port != 53 {
		t.Fatalf("unexpected UDP request: %+v", request)
	}
}
