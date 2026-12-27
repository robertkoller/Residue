-- Camberline control-plane & regional Fly.io tenant router schema (SQLite3)
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE contractors (
  tenant_id TEXT PRIMARY KEY,
  company_name TEXT NOT NULL,
  region TEXT NOT NULL,
  fly_machine_id TEXT NOT NULL,
  litestream_s3_prefix TEXT NOT NULL,
  sqlite_bytes_used INTEGER NOT NULL DEFAULT 0,
  active_car_count INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);

CREATE TABLE gateway_nodes (
  gateway_id TEXT PRIMARY KEY,
  tenant_id TEXT NOT NULL REFERENCES contractors(tenant_id),
  tailscale_ip TEXT NOT NULL UNIQUE,
  arch TEXT NOT NULL DEFAULT 'armv7l',
  firmware_version TEXT NOT NULL,
  last_hoistway_snr_db REAL,
  last_seen_at TEXT NOT NULL
);

CREATE TABLE buildings (
  id TEXT PRIMARY KEY,
  tenant_id TEXT NOT NULL REFERENCES contractors(tenant_id),
  name TEXT NOT NULL,
  jurisdiction_code TEXT NOT NULL
);

CREATE TABLE elevator_cars (
  id TEXT PRIMARY KEY,
  building_id TEXT NOT NULL REFERENCES buildings(id),
  drive_type TEXT NOT NULL,
  rated_speed_fpm INTEGER NOT NULL
);

CREATE TABLE rope_sets (
  id TEXT PRIMARY KEY,
  car_id TEXT NOT NULL REFERENCES elevator_cars(id),
  collar_node_eui TEXT NOT NULL UNIQUE,
  collar_lease_active INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE governor_trip_ledger (
  id TEXT PRIMARY KEY,
  car_id TEXT NOT NULL REFERENCES elevator_cars(id),
  test_category TEXT NOT NULL,
  witness_seal_number TEXT NOT NULL,
  next_due_on TEXT NOT NULL
);

CREATE TABLE entrapment_dispatches (
  id TEXT PRIMARY KEY,
  tenant_id TEXT NOT NULL REFERENCES contractors(tenant_id),
  car_id TEXT NOT NULL REFERENCES elevator_cars(id),
  bridge_surcharge_cents INTEGER NOT NULL DEFAULT 0,
  opened_at TEXT NOT NULL
);

CREATE TABLE billing_ledger_entries (
  id TEXT PRIMARY KEY,
  tenant_id TEXT NOT NULL REFERENCES contractors(tenant_id),
  entry_type TEXT NOT NULL CHECK (entry_type IN ('car_saas', 'entrapment_bridge', 'collar_lease_margin', 'callback_rebate')),
  amount_cents INTEGER NOT NULL,
  reference_id TEXT,
  posted_at TEXT NOT NULL
);
