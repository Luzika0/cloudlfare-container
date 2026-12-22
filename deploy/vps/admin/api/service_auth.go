package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"io"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"time"
)

var serviceNoncePattern = regexp.MustCompile(`^[A-Za-z0-9_-]{24,128}$`)

const serviceClockSkew = 30 * time.Second

// serviceAuth authenticates requests from the separate customer API. The
// nonce table is persistent so replay protection survives Admin API restarts.
func (a *application) serviceAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		secret := os.Getenv("CUSTOMER_SERVICE_HMAC_SECRET")
		if len(secret) < 32 {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "Customer service integration is not configured"})
			return
		}

		customerID := r.Header.Get("X-PNCAM-Service-Customer")
		if !uuidPattern.MatchString(customerID) {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Unauthorized"})
			return
		}

		timestampText := r.Header.Get("X-PNCAM-Service-Timestamp")
		timestamp, err := strconv.ParseInt(timestampText, 10, 64)
		if err != nil {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Unauthorized"})
			return
		}
		now := time.Now()
		signedAt := time.Unix(timestamp, 0)
		if signedAt.Before(now.Add(-serviceClockSkew)) || signedAt.After(now.Add(serviceClockSkew)) {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Expired service assertion"})
			return
		}

		nonce := r.Header.Get("X-PNCAM-Service-Nonce")
		if !serviceNoncePattern.MatchString(nonce) {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Unauthorized"})
			return
		}

		body, err := io.ReadAll(io.LimitReader(r.Body, maxBodyBytes+1))
		if err != nil || len(body) > maxBodyBytes {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "Invalid request body"})
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))

		bodyDigest := sha256.Sum256(body)
		bodyHash := hex.EncodeToString(bodyDigest[:])
		if !hmac.Equal([]byte(bodyHash), []byte(r.Header.Get("X-PNCAM-Service-Content-SHA256"))) {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Invalid service assertion"})
			return
		}

		canonical := "v1\n" + customerID + "\n" + r.Method + "\n" + r.URL.RequestURI() + "\n" +
			timestampText + "\n" + nonce + "\n" + bodyHash
		mac := hmac.New(sha256.New, []byte(secret))
		_, _ = mac.Write([]byte(canonical))
		expected := mac.Sum(nil)
		provided, err := base64.RawURLEncoding.DecodeString(r.Header.Get("X-PNCAM-Service-Signature"))
		if err != nil || !hmac.Equal(expected, provided) {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Invalid service assertion"})
			return
		}

		tx, err := a.db.Begin()
		if err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "Service authentication unavailable"})
			return
		}
		defer tx.Rollback()
		_, err = tx.Exec("DELETE FROM service_nonces WHERE expires_at <= ?", now.Unix())
		if err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "Service authentication unavailable"})
			return
		}
		result, err := tx.Exec("INSERT OR IGNORE INTO service_nonces(nonce, expires_at) VALUES(?, ?)", nonce, now.Add(2*time.Minute).Unix())
		if err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "Service authentication unavailable"})
			return
		}
		inserted, err := result.RowsAffected()
		if err != nil || inserted != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "Replayed service assertion"})
			return
		}
		if err = tx.Commit(); err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "Service authentication unavailable"})
			return
		}

		next.ServeHTTP(w, r)
	})
}

var _ = sql.ErrNoRows
