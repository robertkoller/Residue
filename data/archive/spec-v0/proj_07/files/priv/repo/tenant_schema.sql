PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS buildings (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  street_address TEXT NOT NULL,
  city TEXT NOT NULL,
  state TEXT NOT NULL,
  jurisdiction_code TEXT NOT NULL,
  machine_room_gateway_id TEXT,
  hoistway_snr_db REAL,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS elevator_cars (
  id TEXT PRIMARY KEY,
  building_id TEXT NOT NULL REFERENCES buildings(id),
  car_number TEXT NOT NULL,
  drive_type TEXT NOT NULL CHECK (drive_type IN ('geared_traction', 'gearless_traction', 'hydraulic')),
  rated_speed_fpm INTEGER NOT NULL,
  rated_capacity_lbs INTEGER NOT NULL,
  has_ward_leonard_mg INTEGER NOT NULL DEFAULT 0,
  monthly_saas_cents INTEGER NOT NULL DEFAULT 2800
);

CREATE TABLE IF NOT EXISTS rope_sets (
  id TEXT PRIMARY KEY,
  car_id TEXT NOT NULL REFERENCES elevator_cars(id),
  collar_node_eui TEXT NOT NULL UNIQUE,
  rope_count INTEGER NOT NULL,
  diameter_mm REAL NOT NULL,
  baseline_flux_std REAL NOT NULL,
  sheave_pass_count INTEGER NOT NULL DEFAULT 0,
  last_respliced_at TEXT
);

CREATE TABLE IF NOT EXISTS governor_trip_ledger (
  id TEXT PRIMARY KEY,
  car_id TEXT NOT NULL REFERENCES elevator_cars(id),
  test_category TEXT NOT NULL CHECK (test_category IN ('cat1', 'cat5')),
  tested_on TEXT NOT NULL,
  next_due_on TEXT NOT NULL,
  governor_tripped_fpm INTEGER NOT NULL,
  safety_slide_inches REAL,
  witness_seal_number TEXT NOT NULL,
  qei_inspector_id TEXT NOT NULL,
  passed INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS inspector_seal_vault (
  seal_number TEXT PRIMARY KEY,
  ledger_id TEXT NOT NULL REFERENCES governor_trip_ledger(id),
  jurisdiction_code TEXT NOT NULL,
  sealed_at TEXT NOT NULL,
  elv3_filed_at TEXT
);

CREATE TABLE IF NOT EXISTS entrapment_dispatches (
  id TEXT PRIMARY KEY,
  car_id TEXT NOT NULL REFERENCES elevator_cars(id),
  state TEXT NOT NULL,
  caller_phone TEXT NOT NULL,
  mechanic_id TEXT,
  bridge_surcharge_cents INTEGER NOT NULL DEFAULT 0,
  opened_at TEXT NOT NULL,
  acknowledged_at TEXT,
  cleared_at TEXT
);

-- Litestream WAL compaction guard: keep 500Hz raw waveform blobs bounded under 4GB per tenant.
CREATE TABLE IF NOT EXISTS mfl_waveform_windows (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  rope_set_id TEXT NOT NULL REFERENCES rope_sets(id),
  sheave_pass_count INTEGER NOT NULL,
  sample_rate_hz INTEGER NOT NULL DEFAULT 500,
  peak_z_score REAL NOT NULL,
  waveform_zstd BLOB NOT NULL,
  captured_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_mfl_windows_rope_pass ON mfl_waveform_windows(rope_set_id, sheave_pass_count);

CREATE TABLE IF NOT EXISTS callback_rebate_credits (
  id TEXT PRIMARY KEY,
  dispatch_id TEXT NOT NULL,
  credit_cents INTEGER NOT NULL,
  reason TEXT NOT NULL,
  mechanic_note TEXT,
  issued_at TEXT NOT NULL
);

-- Roadmap: project_plumb_bob hydraulic cylinder seal-leak baseline
CREATE TABLE IF NOT EXISTS hydraulic_pump_baselines (
  car_id TEXT PRIMARY KEY REFERENCES elevator_cars(id),
  cold_start_run_ms INTEGER NOT NULL,
  oil_temp_c REAL,
  updated_at TEXT NOT NULL
);
