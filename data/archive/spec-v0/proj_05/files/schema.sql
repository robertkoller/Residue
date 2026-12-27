-- Larkspur CryoOps canonical database schema (PostgreSQL 16 + TimescaleDB 2.16)

CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS timescaledb;

CREATE TABLE distributors (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    slug TEXT NOT NULL UNIQUE,
    active_cylinder_fee_cents INTEGER NOT NULL DEFAULT 140,
    dot4l_cert_fee_cents INTEGER NOT NULL DEFAULT 8,
    hardware_margin_pct NUMERIC(5, 2) NOT NULL DEFAULT 15.00,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE cylinders (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    serial_number TEXT NOT NULL,
    collar_mac MACADDR UNIQUE,
    dot_spec TEXT NOT NULL DEFAULT 'DOT-4L200',
    service_pressure_psi INTEGER NOT NULL DEFAULT 230,
    tare_weight_kg NUMERIC(7, 2) NOT NULL,
    nominal_boiloff_kg_hr NUMERIC(6, 4) NOT NULL DEFAULT 0.0450,
    is_ivf_cryobank BOOLEAN NOT NULL DEFAULT FALSE,
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'quarantined', 'retired')),
    next_requal_due_at DATE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (distributor_id, serial_number)
);

CREATE TABLE milkrun_stops (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    route_code TEXT NOT NULL,
    region_code TEXT NOT NULL,
    customer_name TEXT NOT NULL,
    customer_type TEXT NOT NULL CHECK (customer_type IN ('ivf_clinic', 'wet_lab', 'aerospace_shop', 'industrial')),
    ambient_temp_f NUMERIC(5, 2),
    bulk_trailer_bol TEXT,
    scheduled_at TIMESTAMPTZ NOT NULL,
    completed_at TIMESTAMPTZ
);

CREATE TABLE custody_hops (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    cylinder_id UUID REFERENCES cylinders(id) ON DELETE SET NULL,
    milkrun_stop_id UUID REFERENCES milkrun_stops(id) ON DELETE SET NULL,
    hop_type TEXT NOT NULL CHECK (hop_type IN ('yard_fill', 'truck_load', 'clinic_drop', 'clinic_pickup', 'sharpie_override', 'quarantine')),
    truck_sqlite_uuid UUID NOT NULL UNIQUE,
    driver_id UUID,
    sharpie_lot_fallback TEXT,
    barcode_unreadable_reason TEXT,
    needs_manual_reconcile BOOLEAN NOT NULL DEFAULT FALSE,
    gross_weight_kg NUMERIC(8, 2),
    recorded_at TIMESTAMPTZ NOT NULL,
    inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE dot4l_inspections (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    cylinder_id UUID NOT NULL REFERENCES cylinders(id) ON DELETE CASCADE,
    test_type TEXT NOT NULL CHECK (test_type IN ('hydrostatic', 'external_visual')),
    rin_number TEXT NOT NULL,
    hydro_test_pressure_psi NUMERIC(7, 1),
    permanent_expansion_pct NUMERIC(5, 2),
    tare_weight_measured_kg NUMERIC(7, 2),
    passed BOOLEAN NOT NULL,
    cert_s3_key TEXT,
    cert_minted_at TIMESTAMPTZ,
    part11_sig_hash TEXT,
    inspected_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE vent_loss_tariffs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    region_code TEXT NOT NULL,
    hose_cooldown_kg NUMERIC(6, 3) NOT NULL DEFAULT 0.850,
    prv_blowdown_kg_per_drop NUMERIC(6, 3) NOT NULL DEFAULT 0.220,
    ambient_slope_per_f NUMERIC(6, 4) NOT NULL DEFAULT 0.0080,
    UNIQUE (distributor_id, region_code)
);

CREATE TABLE cryobank_quench_alerts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    cylinder_id UUID NOT NULL REFERENCES cylinders(id) ON DELETE CASCADE,
    alert_type TEXT NOT NULL DEFAULT 'cryobank_quench_alert',
    severity TEXT NOT NULL CHECK (severity IN ('warning', 'critical')),
    observed_boiloff_kg_hr NUMERIC(7, 4) NOT NULL,
    baseline_boiloff_kg_hr NUMERIC(7, 4) NOT NULL,
    window_date DATE NOT NULL,
    acknowledged_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE billing_ledger_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    event_type TEXT NOT NULL CHECK (event_type IN ('active_cylinder_month', 'dot4l_cert_mint', 'collar_hardware_sale')),
    quantity INTEGER NOT NULL,
    unit_price_cents INTEGER NOT NULL,
    reference_id UUID,
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE dewar_telemetry_frames (
    collar_mac MACADDR NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL,
    distributor_id UUID NOT NULL,
    tare_weight_kg NUMERIC(7, 3) NOT NULL,
    headspace_kpa INTEGER NOT NULL,
    rssi_dbm SMALLINT,
    battery_mv SMALLINT,
    prv_venting BOOLEAN NOT NULL DEFAULT FALSE,
    frost_alarm BOOLEAN NOT NULL DEFAULT FALSE,
    ingested_via TEXT NOT NULL DEFAULT 'lorawan_gateway',
    PRIMARY KEY (collar_mac, recorded_at)
);

SELECT create_hypertable('dewar_telemetry_frames', 'recorded_at', chunk_time_interval => INTERVAL '7 days', if_not_exists => TRUE);
