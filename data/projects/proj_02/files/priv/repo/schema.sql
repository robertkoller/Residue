CREATE EXTENSION IF NOT EXISTS timescaledb;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE mills (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    slug TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    region TEXT NOT NULL,
    aphis_facility_code TEXT,
    per_bf_rate_cents INTEGER NOT NULL DEFAULT 4,
    gateway_lease_cents INTEGER NOT NULL DEFAULT 38000,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE kiln_gateways (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mill_id UUID NOT NULL REFERENCES mills(id),
    nerves_serial TEXT NOT NULL UNIQUE,
    hw_rev TEXT NOT NULL DEFAULT 'cm4-rev4',
    fw_version TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'online',
    last_cpu_temp_c DOUBLE PRECISION,
    poll_interval_ms INTEGER NOT NULL DEFAULT 30000,
    last_seen_at TIMESTAMPTZ,
    inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE kiln_charge_schedules (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mill_id UUID NOT NULL REFERENCES mills(id),
    species TEXT NOT NULL,
    thickness_quarters SMALLINT NOT NULL,
    target_core_temp_c DOUBLE PRECISION NOT NULL DEFAULT 56.0,
    min_sterilization_secs INTEGER NOT NULL DEFAULT 1800,
    target_mc_pct DOUBLE PRECISION NOT NULL DEFAULT 7.5,
    dry_bulb_max_c DOUBLE PRECISION NOT NULL,
    wet_bulb_depression_c DOUBLE PRECISION NOT NULL,
    UNIQUE (mill_id, species, thickness_quarters)
);

CREATE TABLE kiln_charges (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mill_id UUID NOT NULL REFERENCES mills(id),
    gateway_id UUID NOT NULL REFERENCES kiln_gateways(id),
    schedule_id UUID NOT NULL REFERENCES kiln_charge_schedules(id),
    charge_code TEXT NOT NULL,
    total_board_feet NUMERIC(12, 2) NOT NULL DEFAULT 0,
    started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    closed_at TIMESTAMPTZ,
    ispm15_certified_at TIMESTAMPTZ,
    aphis_ephyto_status TEXT NOT NULL DEFAULT 'not_requested',
    UNIQUE (mill_id, charge_code)
);

CREATE TABLE flitches (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mill_id UUID NOT NULL REFERENCES mills(id),
    charge_id UUID REFERENCES kiln_charges(id),
    flitch_tag TEXT NOT NULL,
    species TEXT NOT NULL,
    thickness_quarters SMALLINT NOT NULL,
    width_in NUMERIC(6, 2) NOT NULL,
    length_ft NUMERIC(6, 2) NOT NULL,
    board_feet NUMERIC(10, 2) NOT NULL,
    demo_site_lat DOUBLE PRECISION,
    demo_site_lng DOUBLE PRECISION,
    demo_structure_type TEXT,
    ferro_risk_score DOUBLE PRECISION NOT NULL DEFAULT 0.0,
    metal_hit_count INTEGER NOT NULL DEFAULT 0,
    resonance_pitch_drop_hz DOUBLE PRECISION,
    grade TEXT NOT NULL DEFAULT 'ungraded',
    inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (mill_id, flitch_tag)
);

CREATE TABLE kiln_telemetry (
    time TIMESTAMPTZ NOT NULL,
    gateway_id UUID NOT NULL REFERENCES kiln_gateways(id),
    charge_id UUID REFERENCES kiln_charges(id),
    probe_channel SMALLINT NOT NULL,
    dry_bulb_c DOUBLE PRECISION NOT NULL,
    wet_bulb_c DOUBLE PRECISION NOT NULL,
    core_temp_c DOUBLE PRECISION NOT NULL,
    cm4_cpu_temp_c DOUBLE PRECISION,
    seq_no BIGINT NOT NULL
);

SELECT create_hypertable('kiln_telemetry', 'time', chunk_time_interval => INTERVAL '7 days');
CREATE UNIQUE INDEX kiln_telemetry_gw_seq_idx ON kiln_telemetry (gateway_id, probe_channel, seq_no, time);
CREATE INDEX kiln_telemetry_charge_time_idx ON kiln_telemetry (charge_id, time DESC);

CREATE TABLE metal_scan_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mill_id UUID NOT NULL REFERENCES mills(id),
    flitch_id UUID REFERENCES flitches(id),
    gateway_id UUID NOT NULL REFERENCES kiln_gateways(id),
    planer_line SMALLINT NOT NULL,
    frame_seq BIGINT NOT NULL,
    peak_amplitude_mv DOUBLE PRECISION NOT NULL,
    phase_angle_deg DOUBLE PRECISION NOT NULL,
    risk_score DOUBLE PRECISION NOT NULL,
    hit_count INTEGER NOT NULL DEFAULT 0,
    decimated BOOLEAN NOT NULL DEFAULT FALSE,
    acknowledged_at TIMESTAMPTZ,
    scanned_at TIMESTAMPTZ NOT NULL
);

CREATE UNIQUE INDEX metal_scan_dedup_idx ON metal_scan_events (gateway_id, planer_line, frame_seq);

CREATE TABLE tally_ledger_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mill_id UUID NOT NULL REFERENCES mills(id),
    charge_id UUID REFERENCES kiln_charges(id),
    flitch_id UUID REFERENCES flitches(id),
    gateway_id UUID NOT NULL REFERENCES kiln_gateways(id),
    event_type TEXT NOT NULL,
    idempotency_key TEXT NOT NULL UNIQUE,
    board_feet NUMERIC(10, 2) NOT NULL,
    unit_rate_cents INTEGER NOT NULL,
    amount_cents INTEGER NOT NULL,
    late_replay BOOLEAN NOT NULL DEFAULT FALSE,
    source_seq_at TIMESTAMPTZ NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX tally_ledger_mill_period_idx ON tally_ledger_events (mill_id, recorded_at DESC);