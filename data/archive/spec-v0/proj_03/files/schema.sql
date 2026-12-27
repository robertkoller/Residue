CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE organizations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  slug TEXT UNIQUE NOT NULL,
  active_hive_count INTEGER NOT NULL DEFAULT 0,
  annual_saas_cents INTEGER NOT NULL DEFAULT 240,
  queen_gate_status TEXT NOT NULL DEFAULT 'active' CHECK (queen_gate_status IN ('active', 'past_due', 'suspended')),
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE apiary_yards (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  yard_code TEXT NOT NULL,
  circuit_region TEXT NOT NULL CHECK (circuit_region IN ('ca_almond', 'pnw_berry', 'midwest_clover', 'winter_hold')),
  location GEOGRAPHY(POINT, 4326) NOT NULL,
  county TEXT,
  state_code CHAR(2) NOT NULL,
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (organization_id, yard_code)
);
CREATE INDEX idx_apiary_yards_geo ON apiary_yards USING GIST (location);

CREATE TABLE pallet_loads (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  rfid_tag_id TEXT UNIQUE NOT NULL,
  hive_count INTEGER NOT NULL DEFAULT 4 CHECK (hive_count BETWEEN 1 AND 6),
  current_yard_id UUID REFERENCES apiary_yards(id) ON DELETE SET NULL,
  cdfa_cleared_until TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE pollination_contracts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  broker_slug TEXT NOT NULL,
  orchard_name TEXT NOT NULL,
  orchard_polygon GEOGRAPHY(POLYGON, 4326) NOT NULL,
  required_avg_frames NUMERIC(4,2) NOT NULL DEFAULT 8.00,
  delivered_hive_count INTEGER NOT NULL DEFAULT 0,
  rate_per_hive_cents INTEGER NOT NULL,
  holdback_bps INTEGER NOT NULL DEFAULT 5000,
  broker_split_overrides JSONB NOT NULL DEFAULT '{}'::jsonb,
  status TEXT NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'active', 'auditing', 'settled')),
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_pollination_orchard_geo ON pollination_contracts USING GIST (orchard_polygon);

CREATE TABLE colony_inspections (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  pallet_load_id UUID NOT NULL REFERENCES pallet_loads(id) ON DELETE CASCADE,
  contract_id UUID REFERENCES pollination_contracts(id) ON DELETE SET NULL,
  avg_frame_count NUMERIC(4,2) NOT NULL,
  queen_right BOOLEAN NOT NULL,
  buzz_fft_brood_db DOUBLE PRECISION,
  buzz_fft_frames DOUBLE PRECISION,
  source_tablet_id TEXT NOT NULL,
  crew_role TEXT NOT NULL DEFAULT 'helper',
  inspected_at TIMESTAMPTZ NOT NULL
);
CREATE INDEX idx_colony_inspections_pallet_ts ON colony_inspections (pallet_load_id, inspected_at DESC);

CREATE TABLE varroa_ledger (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  apiary_yard_id UUID NOT NULL REFERENCES apiary_yards(id) ON DELETE RESTRICT,
  pallet_load_id UUID REFERENCES pallet_loads(id) ON DELETE SET NULL,
  alcohol_wash_mites_per_100 DOUBLE PRECISION NOT NULL CHECK (alcohol_wash_mites_per_100 >= 0.0),
  sample_bee_count INTEGER NOT NULL DEFAULT 300,
  treatment_method TEXT CHECK (treatment_method IS NULL OR treatment_method IN ('oxalic_vapor', 'amitraz_strip', 'formic_pro', 'thymol')),
  afb_positive BOOLEAN NOT NULL DEFAULT FALSE,
  sampled_at TIMESTAMPTZ NOT NULL,
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE cdfa_certificates (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  yard_id UUID NOT NULL REFERENCES apiary_yards(id) ON DELETE RESTRICT,
  permit_number TEXT UNIQUE NOT NULL,
  origin_state CHAR(2) NOT NULL,
  destination_county TEXT NOT NULL,
  border_station TEXT NOT NULL,
  pallet_count INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'issued' CHECK (status IN ('issued', 'inspected', 'expired', 'revoked')),
  expires_at TIMESTAMPTZ NOT NULL,
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE waggle_sync_checkpoints (
  tablet_id TEXT PRIMARY KEY,
  last_wal_seq BIGINT NOT NULL,
  payload_sha256 CHAR(64) NOT NULL,
  conflict_count INTEGER NOT NULL DEFAULT 0,
  synced_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
