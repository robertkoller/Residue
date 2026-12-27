CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE EXTENSION IF NOT EXISTS "timescaledb";

CREATE TABLE municipal_districts (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code VARCHAR(16) NOT NULL UNIQUE,
  name TEXT NOT NULL,
  state CHAR(2) NOT NULL,
  annual_saas_fee_cents INTEGER NOT NULL,
  legacy_export_format VARCHAR(32) NOT NULL DEFAULT 'standard',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE food_service_establishments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  district_id UUID NOT NULL REFERENCES municipal_districts(id),
  permit_number VARCHAR(32) NOT NULL,
  business_name TEXT NOT NULL,
  street_address TEXT NOT NULL,
  city TEXT NOT NULL,
  state CHAR(2) NOT NULL,
  zip_code VARCHAR(10) NOT NULL,
  latitude DOUBLE PRECISION NOT NULL,
  longitude DOUBLE PRECISION NOT NULL,
  permit_status VARCHAR(24) NOT NULL DEFAULT 'active',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (district_id, permit_number)
);

CREATE TABLE grease_interceptor_tanks (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  establishment_id UUID NOT NULL REFERENCES food_service_establishments(id),
  capacity_gallons INTEGER NOT NULL,
  baffle_condition VARCHAR(24) NOT NULL CHECK (baffle_condition IN ('intact', 'corroded', 'collapsed', 'missing')),
  interceptor_baffle_score SMALLINT NOT NULL DEFAULT 100,
  last_inspected_at TIMESTAMPTZ
);

CREATE TABLE hauler_trucks (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  district_id UUID NOT NULL REFERENCES municipal_districts(id),
  company_name TEXT NOT NULL,
  dot_number VARCHAR(24) NOT NULL,
  rated_capacity_gallons INTEGER NOT NULL,
  active BOOLEAN NOT NULL DEFAULT true,
  UNIQUE (district_id, dot_number)
);

CREATE TABLE grease_manifest_ledger (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  district_id UUID NOT NULL REFERENCES municipal_districts(id),
  establishment_id UUID NOT NULL REFERENCES food_service_establishments(id),
  hauler_truck_id UUID NOT NULL REFERENCES hauler_trucks(id),
  manifest_number VARCHAR(40) NOT NULL,
  event_type VARCHAR(32) NOT NULL,
  gallons_pumped INTEGER,
  gallons_discharged INTEGER,
  rendering_facility_name TEXT,
  pumped_at TIMESTAMPTZ NOT NULL,
  received_at TIMESTAMPTZ,
  custody_sha256 CHAR(64) NOT NULL,
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE sonar_echo_frames (
  recorded_at TIMESTAMPTZ NOT NULL,
  district_id UUID NOT NULL REFERENCES municipal_districts(id),
  manhole_id BIGINT NOT NULL,
  transducer_temp_c REAL NOT NULL,
  fatberg_depth_mm INTEGER NOT NULL,
  interceptor_baffle_score SMALLINT NOT NULL,
  raw_echo_bins SMALLINT[] NOT NULL
);

SELECT create_hypertable('sonar_echo_frames', 'recorded_at');

CREATE TABLE fog_surcharge_tiers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  district_id UUID NOT NULL REFERENCES municipal_districts(id),
  tier_code VARCHAR(16) NOT NULL,
  min_fog_mg_l INTEGER NOT NULL,
  surcharge_cents_per_ccf INTEGER NOT NULL,
  UNIQUE (district_id, tier_code)
);

CREATE TABLE notice_of_violations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  district_id UUID NOT NULL REFERENCES municipal_districts(id),
  establishment_id UUID NOT NULL REFERENCES food_service_establishments(id),
  violation_code VARCHAR(32) NOT NULL,
  status VARCHAR(24) NOT NULL,
  lob_letter_id VARCHAR(48),
  issued_at TIMESTAMPTZ NOT NULL
);
