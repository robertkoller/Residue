package tenantsieve

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const (
	DormantGraceWindow       = 14 * 24 * time.Hour
	StarterFreeMinDeliveries = 5
)

type EndpointStatus struct {
	EndpointID       string
	ExternalTenantID string
	SubscribedVer    string
	IsQuarantined    bool
	LeasedUntil      *time.Time
	Billable         bool
}

type AttributionEngine struct {
	pg     *pgxpool.Pool
	logger *slog.Logger
}

func NewAttributionEngine(pg *pgxpool.Pool, logger *slog.Logger) *AttributionEngine {
	return &AttributionEngine{pg: pg, logger: logger}
}

// ResolveEndpoint attributes a chalkline delivery event to a tenant_endpoint and checks quarantine_leases.
func (e *AttributionEngine) ResolveEndpoint(ctx context.Context, orgID, externalTenantID, targetURL string) (EndpointStatus, error) {
	const q = `
		SELECT te.id, te.external_tenant_id, te.subscribed_version, te.is_free_sandbox,
		       te.deliveries_30d, te.last_delivery_at, o.plan_tier, ql.leased_until
		FROM tenant_endpoints te
		JOIN organizations o ON o.id = te.org_id
		LEFT JOIN quarantine_leases ql
		  ON ql.tenant_endpoint_id = te.id AND ql.leased_until > now()
		WHERE te.org_id = $1 AND te.external_tenant_id = $2 AND te.target_url = $3
		ORDER BY ql.leased_until DESC NULLS LAST
		LIMIT 1
	`

	var st EndpointStatus
	var isFreeSandbox bool
	var deliveries30d int
	var lastDelivery *time.Time
	var planTier string

	err := e.pg.QueryRow(ctx, q, orgID, externalTenantID, targetURL).Scan(
		&st.EndpointID, &st.ExternalTenantID, &st.SubscribedVer,
		&isFreeSandbox, &deliveries30d, &lastDelivery, &planTier, &st.LeasedUntil,
	)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return EndpointStatus{}, fmt.Errorf("unregistered tenant endpoint %s: %w", externalTenantID, err)
		}
		return EndpointStatus{}, err
	}

	st.IsQuarantined = st.LeasedUntil != nil && st.LeasedUntil.After(time.Now())
	st.Billable = isBillableIntegration(planTier, isFreeSandbox, deliveries30d, lastDelivery)
	return st, nil
}

// isBillableIntegration enforces per-active-integration billing while exempting
// dormant free-tier webhook consumers that smaller dev teams pushed back on.
func isBillableIntegration(planTier string, isFreeSandbox bool, deliveries30d int, lastDelivery *time.Time) bool {
	if isFreeSandbox {
		return false
	}
	if lastDelivery == nil || time.Since(*lastDelivery) > DormantGraceWindow {
		return false
	}
	if planTier == "starter_dev" && deliveries30d < StarterFreeMinDeliveries {
		return false
	}
	return true
}

// AcquireQuarantineLease pauses outbound retry storms for a failing downstream tenant.
func (e *AttributionEngine) AcquireQuarantineLease(ctx context.Context, orgID, endpointID, reason, actor string, ttl time.Duration, budget int) error {
	const ins = `
		INSERT INTO quarantine_leases (org_id, tenant_endpoint_id, reason, retry_budget_remaining, leased_until, created_by)
		VALUES ($1, $2, $3, $4, $5, $6)
	`
	_, err := e.pg.Exec(ctx, ins, orgID, endpointID, reason, budget, time.Now().Add(ttl), actor)
	if err != nil {
		return fmt.Errorf("acquire quarantine lease: %w", err)
	}
	e.logger.Info("quarantine_lease acquired", "org_id", orgID, "endpoint_id", endpointID, "ttl", ttl.String())
	return nil
}

// RecordChalklineHeartbeat increments 30d delivery counters without storing payload data.
func (e *AttributionEngine) RecordChalklineHeartbeat(ctx context.Context, endpointID string) error {
	const upd = `
		UPDATE tenant_endpoints
		SET deliveries_30d = deliveries_30d + 1,
		    last_delivery_at = now(),
		    billable_since = COALESCE(billable_since, now())
		WHERE id = $1
	`
	_, err := e.pg.Exec(ctx, upd, endpointID)
	return err
}
