-- PomeGrid Systems core PostgreSQL + TimescaleDB schema
-- Target: PostgreSQL 16 + TimescaleDB 2.14+

CREATE EXTENSION IF NOT EXISTS timescaledb;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE packinghouses (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code VARCHAR(16) NOT NULL UNIQUE,
    name TEXT NOT NULL,
    valley VARCHAR(32) NOT NULL CHECK (valley IN ('yakima', 'wenatchee', 'hood_river')),
    licensed_bin_capacity INTEGER NOT NULL CHECK (licensed_bin_capacity > 0),
    ach_clearing_bps INTEGER NOT NULL DEFAULT 15,
    shrink_allocation_mode VARCHAR(32) NOT NULL DEFAULT 'pro_rata_grade',
    grant_pud_tariff_enrolled BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE ca_rooms (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    packinghouse_id UUID NOT NULL REFERENCES packinghouses(id),
    room_code VARCHAR(16) NOT NULL,
    bin_capacity INTEGER NOT NULL,
    target_o2_pct NUMERIC(4,2) NOT NULL DEFAULT 1.50,
    target_co2_pct NUMERIC(4,2) NOT NULL DEFAULT 1.20,
    target_temp_f NUMERIC(5,2) NOT NULL DEFAULT 33.50,
    min_half_life_min NUMERIC(5,2) NOT NULL DEFAULT 10.00,
    status VARCHAR(24) NOT NULL DEFAULT 'idle',
    UNIQUE (packinghouse_id, room_code)
);

CREATE TABLE orchard_lots (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    packinghouse_id UUID NOT NULL REFERENCES packinghouses(id),
    grower_code VARCHAR(24) NOT NULL,
    variety VARCHAR(32) NOT NULL,
    block_name TEXT,
    harvest_date DATE NOT NULL,
    brix_avg NUMERIC(4,2),
    received_bins INTEGER NOT NULL DEFAULT 0,
    received_net_lbs NUMERIC(12,2) NOT NULL DEFAULT 0,
    phyto_export_target VARCHAR(16),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Append-only ledger; room inventory views aggregate from here
CREATE TABLE bin_lot_ledger (
    id BIGSERIAL PRIMARY KEY,
    packinghouse_id UUID NOT NULL REFERENCES packinghouses(id),
    room_id UUID REFERENCES ca_rooms(id),
    orchard_lot_id UUID NOT NULL REFERENCES orchard_lots(id),
    event_type VARCHAR(24) NOT NULL CHECK (event_type IN ('LOAD_ROOM', 'UNLOAD_ROOM', 'MOVE_BIN', 'PACK_DUMP', 'SAMPLE_BRIX')),
    bin_delta INTEGER NOT NULL,
    forklift_operator_id VARCHAR(32) NOT NULL,
    scanner_device_id VARCHAR(32) NOT NULL,
    client_tx_id UUID NOT NULL UNIQUE,
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_bin_lot_ledger_room ON bin_lot_ledger (room_id, recorded_at DESC);
CREATE INDEX idx_bin_lot_ledger_lot ON bin_lot_ledger (orchard_lot_id, recorded_at DESC);

CREATE TABLE telemetry_frames (
    time TIMESTAMPTZ NOT NULL,
    packinghouse_id UUID NOT NULL,
    room_id UUID NOT NULL,
    gateway_id VARCHAR(32) NOT NULL,
    o2_pct NUMERIC(5,2),
    co2_pct NUMERIC(5,2),
    ethylene_ppm NUMERIC(7,3),
    supply_air_f NUMERIC(5,2),
    return_air_f NUMERIC(5,2),
    room_pressure_pa NUMERIC(7,2),
    defrost_active BOOLEAN NOT NULL DEFAULT FALSE,
    raw_flags INTEGER NOT NULL DEFAULT 0
);

SELECT create_hypertable('telemetry_frames', 'time', chunk_time_interval => INTERVAL '7 days');
CREATE INDEX idx_telemetry_room_time ON telemetry_frames (room_id, time DESC);

-- NOTE: Do not re-enable telemetry_hourly_cagg auto-refresh during Oct 1-25 harvest peak;
-- ScrubberCadence falls back to direct chunk queries when harvest_peak_bypass is active.

CREATE TABLE seal_decay_tests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_id UUID NOT NULL REFERENCES ca_rooms(id),
    tested_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    duration_minutes NUMERIC(6,2) NOT NULL,
    initial_pressure_pa NUMERIC(7,2) NOT NULL,
    final_pressure_pa NUMERIC(7,2) NOT NULL,
    half_life_minutes NUMERIC(6,2) NOT NULL,
    ambient_temp_f NUMERIC(5,2),
    passed BOOLEAN NOT NULL,
    notes TEXT
);

CREATE TABLE scrubber_cycles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_id UUID NOT NULL REFERENCES ca_rooms(id),
    started_at TIMESTAMPTZ NOT NULL,
    ended_at TIMESTAMPTZ,
    scrubber_type VARCHAR(24) NOT NULL CHECK (scrubber_type IN ('hydrated_lime', 'activated_carbon', 'catalytic_ethylene')),
    co2_removed_kg NUMERIC(8,2),
    ethylene_ppm_delta NUMERIC(7,3),
    kwh_consumed NUMERIC(8,2)
);

CREATE TABLE grower_settlement_runs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    packinghouse_id UUID NOT NULL REFERENCES packinghouses(id),
    orchard_lot_id UUID NOT NULL REFERENCES orchard_lots(id),
    run_date DATE NOT NULL DEFAULT CURRENT_DATE,
    packed_lbs NUMERIC(12,2) NOT NULL,
    cull_lbs NUMERIC(12,2) NOT NULL,
    moisture_shrink_lbs NUMERIC(12,2) NOT NULL DEFAULT 0,
    shrink_rule_applied VARCHAR(32) NOT NULL,
    gross_payout_cents BIGINT NOT NULL,
    clearing_fee_cents BIGINT NOT NULL,
    ach_batch_ref VARCHAR(64),
    status VARCHAR(24) NOT NULL DEFAULT 'draft',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
