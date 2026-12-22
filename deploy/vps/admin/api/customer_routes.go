package main

import (
	"database/sql"
	"net/http"
	"strings"
)

// customerAccounts is the create-only collection endpoint for the trusted
// customer service. The service supplies a UUID so it can reconcile retries.
func (a *application) customerAccounts(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "Method not allowed"})
		return
	}
	body, err := readJSON(r)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "Invalid account request"})
		return
	}
	a.createAccount(w, r, body)
}

// customerAccount exposes only the single UUID named in the signed request.
// It never returns the full administrator account list or online-session list.
func (a *application) customerAccount(w http.ResponseWriter, r *http.Request) {
	id := strings.ToLower(strings.TrimPrefix(r.URL.Path, "/internal/v1/customer/accounts/"))
	if !uuidPattern.MatchString(id) || strings.Contains(id, "/") {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "Not found"})
		return
	}

	switch r.Method {
	case http.MethodGet:
		var row struct {
			UUID, Name, Created string
			Enabled bool
			Device, HWID, Peak, Validity, IP int
			First, Expiry sql.NullString
			Quota, Used int64
		}
		err := a.db.QueryRow(
			"SELECT uuid,name,created_at,enabled,device_limit,hwid_limit,peak_devices,validity_days,first_used_at,expires_at,bandwidth_limit_bytes,used_bytes,client_ip_limit FROM accounts WHERE uuid=?",
			id,
		).Scan(&row.UUID, &row.Name, &row.Created, &row.Enabled, &row.Device, &row.HWID, &row.Peak, &row.Validity, &row.First, &row.Expiry, &row.Quota, &row.Used, &row.IP)
		if err == sql.ErrNoRows {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "Account not found"})
			return
		}
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "Could not read account"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"account": map[string]any{
			"uuid": row.UUID, "name": row.Name, "enabled": row.Enabled, "createdAt": row.Created,
			"deviceLimit": row.Device, "hwidLimit": row.HWID, "peakDevices": row.Peak,
			"validityDays": row.Validity, "firstUsedAt": nullString(row.First), "expiresAt": nullString(row.Expiry),
			"bandwidthLimitBytes": row.Quota, "bandwidthLimitGb": float64(row.Quota) / 1e9,
			"usedBytes": row.Used, "clientIpLimit": row.IP,
		}})
	case http.MethodPatch:
		body, err := readJSON(r)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "Invalid account update"})
			return
		}
		a.patchAccount(w, id, body)
	default:
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "Method not allowed"})
	}
}
