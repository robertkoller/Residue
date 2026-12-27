-- Battenbox control-plane schema (PostgreSQL 16)
-- Delivery histograms and latency rollups live in per-org DuckDB files.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE organizations (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    slug            TEXT NOT NULL UNIQUE,
    name            TEXT NOT NULL,
    plan_tier       TEXT NOT NULL CHECK (plan_tier IN ('starter_dev', 'growth', 'enterprise_byo')),
    byo_s3_bucket   TEXT,
    byo_s3_region   TEXT NOT NULL DEFAULT 'us-east-1',
    slack_webhook   TEXT,
    linear_team_key TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE event_schemas (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id          UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    event_type      TEXT NOT NULL,
    version_tag     TEXT NOT NULL,
    canonical_hash  TEXT NOT NULL,
    field_spec_json JSONB NOT NULL,
    strict_mode     BOOLEAN NOT NULL DEFAULT true,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (org_id, event_type, version_tag)
);

CREATE TABLE tenant_endpoints (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id              UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    external_tenant_id  TEXT NOT NULL,
    target_url          TEXT NOT NULL,
    subscribed_version  TEXT NOT NULL,
    is_active           BOOLEAN NOT NULL DEFAULT true,
    is_free_sandbox     BOOLEAN NOT NULL DEFAULT false,
    deliveries_30d      INTEGER NOT NULL DEFAULT 0,
    last_delivery_at    TIMESTAMPTZ,
    billable_since      TIMESTAMPTZ,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (org_id, external_tenant_id, target_url)
);

CREATE TABLE schema_fingerprints (
    id                  BIGSERIAL PRIMARY KEY,
    org_id              UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    event_schema_id     UUID NOT NULL REFERENCES event_schemas(id) ON DELETE CASCADE,
    tenant_endpoint_id  UUID NOT NULL REFERENCES tenant_endpoints(id) ON DELETE CASCADE,
    field_path_hash     TEXT NOT NULL,
    inferred_type       TEXT NOT NULL,
    is_nullable         BOOLEAN NOT NULL DEFAULT false,
    chalkline_version   TEXT NOT NULL,
    seen_at             TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_fingerprints_lookup
    ON schema_fingerprints (org_id, event_schema_id, seen_at DESC);

CREATE TABLE drift_incidents (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id              UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    event_schema_id     UUID NOT NULL REFERENCES event_schemas(id) ON DELETE CASCADE,
    tenant_endpoint_id  UUID REFERENCES tenant_endpoints(id) ON DELETE SET NULL,
    drift_kind          TEXT NOT NULL CHECK (drift_kind IN ('breaking_removal', 'type_mismatch', 'additive_field')),
    missing_paths       TEXT[] NOT NULL DEFAULT '{}',
    added_paths         TEXT[] NOT NULL DEFAULT '{}',
    severity            TEXT NOT NULL CHECK (severity IN ('info', 'warn', 'critical')),
    notified_slack      BOOLEAN NOT NULL DEFAULT false,
    notified_linear     BOOLEAN NOT NULL DEFAULT false,
    detected_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    resolved_at         TIMESTAMPTZ
);

CREATE TABLE quarantine_leases (
    id                      UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id                  UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    tenant_endpoint_id      UUID NOT NULL REFERENCES tenant_endpoints(id) ON DELETE CASCADE,
    reason                  TEXT NOT NULL,
    retry_budget_remaining  INTEGER NOT NULL DEFAULT 0,
    leased_until            TIMESTAMPTZ NOT NULL,
    created_by              TEXT NOT NULL,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_quarantine_active
    ON quarantine_leases (tenant_endpoint_id, leased_until);

CREATE TABLE replay_vault_refs (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id              UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    tenant_endpoint_id  UUID NOT NULL REFERENCES tenant_endpoints(id) ON DELETE CASCADE,
    delivery_id         TEXT NOT NULL,
    s3_bucket           TEXT NOT NULL,
    s3_region           TEXT NOT NULL,
    s3_object_key       TEXT NOT NULL,
    payload_sha256      TEXT NOT NULL,
    byte_size           INTEGER NOT NULL,
    expires_at          TIMESTAMPTZ NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (org_id, delivery_id)
);

CREATE TABLE integration_billing_snapshots (
    id                      BIGSERIAL PRIMARY KEY,
    org_id                  UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    period_month            TEXT NOT NULL,
    active_billable_count   INTEGER NOT NULL,
    grace_inactive_count    INTEGER NOT NULL,
    computed_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (org_id, period_month)
);
