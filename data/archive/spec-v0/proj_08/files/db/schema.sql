-- KierFlux plant-local schema (PostgreSQL 16 + TimescaleDB)

CREATE EXTENSION IF NOT EXISTS timescaledb;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE greige_rolls (
  roll_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  mill_lot_code TEXT NOT NULL UNIQUE,
  fiber_spec TEXT NOT NULL, -- e.g. '70D_RIPSTOP_NYLON', 'CORDURA_500D', 'MERINO_80_20'
  raw_yards NUMERIC(10, 2) NOT NULL CHECK (raw_yards > 0),
  raw_weight_kg NUMERIC(10, 3) NOT NULL CHECK (raw_weight_kg > 0),
  moisture_regain_pct NUMERIC(5, 2) NOT NULL DEFAULT 4.50,
  shrinkage_allowance_pct NUMERIC(5, 2) NOT NULL DEFAULT 2.25,
  received_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE mrsl_cert_lots (
  cert_lot_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  chemical_name TEXT NOT NULL,
  zdhc_level SMALLINT NOT NULL CHECK (zdhc_level IN (1, 2, 3)),
  cas_number TEXT NOT NULL,
  drum_barcode TEXT NOT NULL UNIQUE,
  qty_kg_remaining NUMERIC(10, 3) NOT NULL CHECK (qty_kg_remaining >= 0),
  expires_on DATE NOT NULL,
  cas_verified BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE dye_batches (
  batch_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  greige_roll_id UUID NOT NULL REFERENCES greige_rolls(roll_id),
  vat_id TEXT NOT NULL,
  shade_standard_code TEXT NOT NULL,
  target_delta_e NUMERIC(4, 2) NOT NULL DEFAULT 1.20,
  customer_code TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('QUEUED', 'SCOURING', 'DYEING', 'QC_HOLD', 'PASSED', 'RE_DYE')),
  dyed_kg NUMERIC(10, 3),
  started_at TIMESTAMPTZ,
  completed_at TIMESTAMPTZ
);

CREATE TABLE bath_recipes (
  recipe_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id UUID NOT NULL REFERENCES dye_batches(batch_id),
  version_num INTEGER NOT NULL DEFAULT 1,
  liquor_ratio NUMERIC(5, 2) NOT NULL, -- e.g. 1:10 stored as 10.00
  max_temp_c NUMERIC(5, 2) NOT NULL,
  source_plant_code TEXT NOT NULL,
  water_hardness_ppm NUMERIC(6, 1),
  generated_by_oracle BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (batch_id, version_num)
);

CREATE TABLE recipe_components (
  component_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  recipe_id UUID NOT NULL REFERENCES bath_recipes(recipe_id) ON DELETE CASCADE,
  cert_lot_id UUID NOT NULL REFERENCES mrsl_cert_lots(cert_lot_id),
  role TEXT NOT NULL CHECK (role IN ('DYE', 'SEQUESTRANT', 'LEVELING', 'ACID_DONOR', 'OBA')),
  grams_per_liter NUMERIC(9, 4) NOT NULL CHECK (grams_per_liter >= 0),
  dispense_seq SMALLINT NOT NULL
);

CREATE TABLE dispense_events (
  event_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id UUID NOT NULL REFERENCES dye_batches(batch_id),
  recipe_id UUID NOT NULL REFERENCES bath_recipes(recipe_id),
  cert_lot_id UUID NOT NULL REFERENCES mrsl_cert_lots(cert_lot_id),
  grams_dispensed NUMERIC(10, 3) NOT NULL CHECK (grams_dispensed > 0),
  client_idempotency_key TEXT NOT NULL UNIQUE,
  operator_badge TEXT NOT NULL,
  recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE spectro_readings (
  reading_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id UUID NOT NULL REFERENCES dye_batches(batch_id),
  illuminant TEXT NOT NULL,
  observer_deg SMALLINT NOT NULL DEFAULT 10,
  l_star NUMERIC(6, 3) NOT NULL,
  a_star NUMERIC(6, 3) NOT NULL,
  b_star NUMERIC(6, 3) NOT NULL,
  delta_e_cmc NUMERIC(5, 3) NOT NULL,
  uv_included BOOLEAN NOT NULL DEFAULT true,
  driver_fallback_applied BOOLEAN NOT NULL DEFAULT false,
  scanned_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE re_dye_rebates (
  rebate_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id UUID NOT NULL REFERENCES dye_batches(batch_id),
  original_recipe_id UUID NOT NULL REFERENCES bath_recipes(recipe_id),
  measured_delta_e NUMERIC(5, 3) NOT NULL,
  throughput_fee_cents INTEGER NOT NULL,
  rebate_cents INTEGER NOT NULL,
  sla_triggered BOOLEAN NOT NULL DEFAULT false,
  synced_to_aws_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE vat_telemetry (
  time TIMESTAMPTZ NOT NULL,
  vat_id TEXT NOT NULL,
  batch_id UUID REFERENCES dye_batches(batch_id),
  temp_c NUMERIC(5, 2) NOT NULL,
  pressure_bar NUMERIC(5, 3) NOT NULL,
  flow_lpm NUMERIC(6, 2) NOT NULL,
  ph NUMERIC(4, 2) NOT NULL
);

SELECT create_hypertable('vat_telemetry', 'time', if_not_exists => TRUE);
CREATE INDEX idx_vat_telemetry_vat_time ON vat_telemetry (vat_id, time DESC);
CREATE INDEX idx_spectro_batch_scanned ON spectro_readings (batch_id, scanned_at DESC);
