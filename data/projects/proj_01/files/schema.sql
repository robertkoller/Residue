PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS vessels (
    id TEXT PRIMARY KEY,
    code TEXT NOT NULL UNIQUE,
    material TEXT NOT NULL CHECK (material IN ('hdpe_tote_200', 'oak_barrel_53', 'fiberglass_vat')),
    capacity_gal INTEGER NOT NULL,
    warehouse_zone TEXT NOT NULL,
    lora_deveui TEXT UNIQUE,
    cert_profile TEXT NOT NULL DEFAULT 'conventional'
        CHECK (cert_profile IN ('conventional', 'usda_organic', 'ou_kosher', 'organic_kosher')),
    probe_calibrated_at TEXT,
    status TEXT NOT NULL DEFAULT 'idle',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS brine_batches (
    id TEXT PRIMARY KEY,
    vessel_id TEXT NOT NULL REFERENCES vessels(id),
    batch_code TEXT NOT NULL UNIQUE,
    product_line TEXT NOT NULL,
    target_ph_max REAL NOT NULL DEFAULT 4.60,
    salinity_pct REAL NOT NULL,
    certification_status TEXT NOT NULL DEFAULT 'conventional',
    cip_verified_at TEXT,
    started_at TEXT NOT NULL,
    equilibrium_reached_at TEXT,
    closed_at TEXT
);

CREATE TABLE IF NOT EXISTS ph_readings (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    vessel_id TEXT NOT NULL REFERENCES vessels(id),
    batch_id TEXT REFERENCES brine_batches(id),
    recorded_at TEXT NOT NULL,
    ph_raw REAL NOT NULL,
    ph_compensated REAL NOT NULL,
    temp_c REAL NOT NULL,
    mv_signal REAL NOT NULL,
    salinity_drift_mv REAL NOT NULL DEFAULT 0.0,
    ambient_rh_pct REAL,
    quality_flag TEXT NOT NULL DEFAULT 'ok'
);

CREATE INDEX IF NOT EXISTS idx_ph_readings_batch_time
    ON ph_readings (batch_id, recorded_at);

CREATE TABLE IF NOT EXISTS lot_genealogy (
    id TEXT PRIMARY KEY,
    batch_id TEXT NOT NULL REFERENCES brine_batches(id),
    raw_lot_code TEXT NOT NULL,
    supplier_name TEXT NOT NULL,
    produce_type TEXT NOT NULL,
    organic_cert_ref TEXT,
    received_at TEXT NOT NULL,
    weight_lbs REAL NOT NULL,
    finished_case_gtin TEXT,
    cases_packed INTEGER NOT NULL DEFAULT 0,
    packed_at TEXT
);

CREATE TABLE IF NOT EXISTS compliance_seals (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    batch_id TEXT REFERENCES brine_batches(id),
    seal_code TEXT NOT NULL UNIQUE,
    case_gtin TEXT NOT NULL,
    invoice_id TEXT,
    netsuite_fulfillment_id TEXT NOT NULL,
    sales_order_ref TEXT NOT NULL,
    cases_billed INTEGER NOT NULL,
    unit_rate_mills INTEGER NOT NULL DEFAULT 15,
    is_backorder_split INTEGER NOT NULL DEFAULT 0,
    reconciled_at TEXT NOT NULL,
    UNIQUE (netsuite_fulfillment_id, case_gtin)
);

CREATE INDEX IF NOT EXISTS idx_seals_so_gtin
    ON compliance_seals (sales_order_ref, case_gtin);

CREATE TABLE IF NOT EXISTS gateway_leases (
    id TEXT PRIMARY KEY,
    gateway_eui TEXT NOT NULL UNIQUE,
    serial_no TEXT NOT NULL,
    installed_at TEXT NOT NULL,
    contract_months INTEGER NOT NULL DEFAULT 24,
    monthly_facility_cents INTEGER NOT NULL DEFAULT 39000,
    status TEXT NOT NULL DEFAULT 'active'
);

CREATE TABLE IF NOT EXISTS fda_filings (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    batch_id TEXT NOT NULL REFERENCES brine_batches(id),
    sid_number TEXT NOT NULL,
    process_authority_name TEXT NOT NULL,
    scheduled_process_code TEXT NOT NULL,
    equilibrium_ph REAL NOT NULL,
    hold_hours REAL NOT NULL,
    pdf_sha256 TEXT NOT NULL,
    generated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_checkpoints (
    device_id TEXT PRIMARY KEY,
    last_seq INTEGER NOT NULL DEFAULT 0,
    flushed_at TEXT NOT NULL,
    last_idempotency_key TEXT
);
