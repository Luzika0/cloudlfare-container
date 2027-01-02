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

// Even a previously trusted service must no longer have a route.
func TestAdminOnlyRoutes(t *testing.T) {
	t.Setenv("CUSTOMER_SERVICE_HMAC_SECRET", testCustomerServiceSecret)
	h := testApp(t).handler()
	for _, path := range []string{
		"/internal/v1/customer/accounts",
		"/internal/v1/customer/accounts/11111111-1111-4111-8111-111111111111",
		"/portal", "/reseller", "/api/portal/orders",
	} {
		for _, method := range []string{"GET", "POST", "PATCH", "DELETE"} {
			w := httptest.NewRecorder()
			h.ServeHTTP(w, signedCustomerRequest(t, method, path, "legacy-nonce-that-is-long-enough"))
			if w.Code != http.StatusNotFound && w.Code != http.StatusMethodNotAllowed {
				t.Fatalf("%s %s returned %d", method, path, w.Code)
			}
		}
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, signedCustomerRequest(t, "GET", "/api/accounts", "legacy-nonce-that-is-long-enough"))
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("admin accounts returned %d without login", w.Code)
	}
}
