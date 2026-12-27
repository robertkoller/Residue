package web

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"battenbox.internal/internal/backoffsim"
	"battenbox.internal/internal/driftwatch"
	"battenbox.internal/internal/replayvault"
	"battenbox.internal/internal/tenantsieve"
)

const maxAnalyticsLookback = 31 * 24 * time.Hour

type DuckOpener interface {
	OpenOrgDB(ctx context.Context, orgID string) (*sql.DB, error)
}

type Deps struct {
	Logger *slog.Logger
	PG     *pgxpool.Pool
	Ducks  DuckOpener
	Drift  *driftwatch.Service
	Sieve  *tenantsieve.AttributionEngine
	Sim    *backoffsim.Simulator
	Vault  *replayvault.S3Proxy
}

type Handler struct {
	deps Deps
}

func NewRouter(d Deps) http.Handler {
	h := &Handler{deps: d}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", h.handleHealth)
	mux.HandleFunc("POST /api/v1/chalkline/ingest", h.handleChalklineIngest)
	mux.HandleFunc("GET /orgs/{orgID}/analytics", h.handleDeliveryAnalytics)
	mux.HandleFunc("POST /orgs/{orgID}/backoff-sim", h.handleBackoffSim)
	mux.HandleFunc("GET /orgs/{orgID}/replay/{deliveryID}", h.handleReplayPresign)
	return mux
}

func (h *Handler) handleHealth(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ok\n"))
}

type chalklineBatch struct {
	OrgID            string                      `json:"org_id"`
	ExternalTenantID string                      `json:"external_tenant_id"`
	TargetURL        string                      `json:"target_url"`
	EventVersion     string                      `json:"event_version"`
	Signatures       []driftwatch.FieldSignature `json:"signatures"`
	StatusCode       int                         `json:"status_code"`
	LatencyMS        int                         `json:"latency_ms"`
	DeliveryID       string                      `json:"delivery_id"`
}

func (h *Handler) handleChalklineIngest(w http.ResponseWriter, r *http.Request) {
	var batch chalklineBatch
	if err := json.NewDecoder(r.Body).Decode(&batch); err != nil {
		http.Error(w, "invalid chalkline payload", http.StatusBadRequest)
		return
	}

	ep, err := h.deps.Sieve.ResolveEndpoint(r.Context(), batch.OrgID, batch.ExternalTenantID, batch.TargetURL)
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	if !ep.IsQuarantined {
		_ = h.deps.Sieve.RecordChalklineHeartbeat(r.Context(), ep.EndpointID)
	}

	duckDB, err := h.deps.Ducks.OpenOrgDB(r.Context(), batch.OrgID)
	if err == nil {
		_, _ = duckDB.ExecContext(r.Context(),
			`INSERT INTO delivery_attempts VALUES (?, ?, ?, ?, ?)`,
			batch.DeliveryID, ep.EndpointID, batch.StatusCode, batch.LatencyMS, time.Now().UTC(),
		)
	}

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"endpoint_id": ep.EndpointID,
		"quarantined": ep.IsQuarantined,
		"billable":    ep.Billable,
	})
}

func (h *Handler) handleDeliveryAnalytics(w http.ResponseWriter, r *http.Request) {
	orgID := r.PathValue("orgID")
	days, _ := strconv.Atoi(r.URL.Query().Get("days"))
	if days <= 0 || time.Duration(days)*24*time.Hour > maxAnalyticsLookback {
		// Cap DuckDB scan window to 31 days to avoid cgo memory spikes.
		days = 31
	}

	duckDB, err := h.deps.Ducks.OpenOrgDB(r.Context(), orgID)
	if err != nil {
		http.Error(w, "analytics store unavailable", http.StatusInternalServerError)
		return
	}

	since := time.Now().UTC().Add(-time.Duration(days) * 24 * time.Hour)
	var total int
	var p95 float64
	err = duckDB.QueryRowContext(r.Context(),
		`SELECT COUNT(*), COALESCE(quantile_cont(latency_ms, 0.95), 0) FROM delivery_attempts WHERE attempted_at >= ?`,
		since,
	).Scan(&total, &p95)
	if err != nil {
		http.Error(w, "query failed", http.StatusInternalServerError)
		return
	}

	if r.Header.Get("HX-Request") == "true" {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = fmt.Fprintf(w, `<div id="analytics-card" class="metric">%d deliveries (p95: %.1fms)</div>`, total, p95)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"total": total, "p95_ms": p95, "window_days": days})
}

func (h *Handler) handleBackoffSim(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Failures int                    `json:"failures"`
		Outage   int                    `json:"outage_minutes"`
		Policy   backoffsim.RetryPolicy `json:"policy"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "bad simulation request", http.StatusBadRequest)
		return
	}
	res := h.deps.Sim.SimulateRetryStorm(req.Failures, req.Outage, req.Policy, time.Now().UnixNano())
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(res)
}

func (h *Handler) handleReplayPresign(w http.ResponseWriter, r *http.Request) {
	orgID := r.PathValue("orgID")
	deliveryID := r.PathValue("deliveryID")

	var ref replayvault.VaultRef
	err := h.deps.PG.QueryRow(r.Context(),
		`SELECT delivery_id, s3_bucket, s3_region, s3_object_key, payload_sha256 FROM replay_vault_refs WHERE org_id = $1 AND delivery_id = $2`,
		orgID, deliveryID,
	).Scan(&ref.DeliveryID, &ref.Bucket, &ref.Region, &ref.ObjectKey, &ref.SHA256)
	if err != nil {
		http.Error(w, "replay reference not found", http.StatusNotFound)
		return
	}

	url, err := h.deps.Vault.PresignPayloadFetch(r.Context(), ref)
	if err != nil {
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]string{"presigned_url": url, "sha256": ref.SHA256})
}
