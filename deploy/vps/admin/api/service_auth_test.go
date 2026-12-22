package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"
	"time"
)

const testCustomerServiceSecret = "ci-only-test-secret-01234567890123456789012345678901"

func signedCustomerRequest(t *testing.T, method, path, nonce string) *http.Request {
	t.Helper()
	timestamp := strconv.FormatInt(time.Now().Unix(), 10)
	bodyHashBytes := sha256.Sum256(nil)
	bodyHash := hex.EncodeToString(bodyHashBytes[:])
	customerID := "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
	canonical := "v1\n" + customerID + "\n" + method + "\n" + path + "\n" +
		timestamp + "\n" + nonce + "\n" + bodyHash
	mac := hmac.New(sha256.New, []byte(testCustomerServiceSecret))
	_, _ = mac.Write([]byte(canonical))
	signature := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))

	req := httptest.NewRequest(method, path, nil)
	req.Header.Set("X-PNCAM-Service-Customer", customerID)
	req.Header.Set("X-PNCAM-Service-Timestamp", timestamp)
	req.Header.Set("X-PNCAM-Service-Nonce", nonce)
	req.Header.Set("X-PNCAM-Service-Content-SHA256", bodyHash)
	req.Header.Set("X-PNCAM-Service-Signature", signature)
	return req
}

func TestCustomerServiceHMACAccountReadAndReplayProtection(t *testing.T) {
	t.Setenv("CUSTOMER_SERVICE_HMAC_SECRET", testCustomerServiceSecret)
	a := testApp(t)
	handler := a.handler()
	path := "/internal/v1/customer/accounts/11111111-1111-4111-8111-111111111111"

	first := httptest.NewRecorder()
	handler.ServeHTTP(first, signedCustomerRequest(t, http.MethodGet, path, "first-nonce-01234567890123456789"))
	if first.Code != http.StatusOK {
		t.Fatalf("signed customer read status=%d body=%s", first.Code, first.Body.String())
	}

	replay := httptest.NewRecorder()
	handler.ServeHTTP(replay, signedCustomerRequest(t, http.MethodGet, path, "first-nonce-01234567890123456789"))
	if replay.Code != http.StatusUnauthorized {
		t.Fatalf("replayed request status=%d, want 401", replay.Code)
	}
}

func TestCustomerServiceHMACRejectsTamperedRequestTarget(t *testing.T) {
	t.Setenv("CUSTOMER_SERVICE_HMAC_SECRET", testCustomerServiceSecret)
	a := testApp(t)
	handler := a.handler()
	req := signedCustomerRequest(t, http.MethodGet,
		"/internal/v1/customer/accounts/11111111-1111-4111-8111-111111111111",
		"tamper-nonce-01234567890123456789")
	req.URL.RawQuery = "other=target"

	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("tampered request status=%d, want 401", rec.Code)
	}
}

func TestCustomerServiceHMACFailsClosedWhenSecretMissing(t *testing.T) {
	t.Setenv("CUSTOMER_SERVICE_HMAC_SECRET", "")
	a := testApp(t)
	req := signedCustomerRequest(t, http.MethodGet,
		"/internal/v1/customer/accounts/11111111-1111-4111-8111-111111111111",
		"missing-secret-nonce-0123456789")
	rec := httptest.NewRecorder()
	a.handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("missing-secret status=%d, want 503", rec.Code)
	}
}
