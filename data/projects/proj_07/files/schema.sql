-- Kinsward PostgreSQL Schema

CREATE TABLE firms (
  id BIGSERIAL PRIMARY KEY,
  name VARCHAR(255) NOT NULL,
  bar_state VARCHAR(2) NOT NULL,
  billing_plan VARCHAR(50) NOT NULL DEFAULT 'per_active_ward',
  active_ward_rate_cents INTEGER NOT NULL DEFAULT 4500,
  packet_fee_cents INTEGER NOT NULL DEFAULT 7500,
  plaid_pilot_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  family_portal_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE attorneys (
  id BIGSERIAL PRIMARY KEY,
  firm_id BIGINT NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
  email VARCHAR(255) NOT NULL UNIQUE,
  full_name VARCHAR(255) NOT NULL,
  bar_number VARCHAR(64),
  role VARCHAR(32) NOT NULL DEFAULT 'associate',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE wards (
  id BIGSERIAL PRIMARY KEY,
  firm_id BIGINT NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
  full_name VARCHAR(255) NOT NULL,
  date_of_birth DATE,
  ssn_last4 VARCHAR(4),
  residence_type VARCHAR(64) NOT NULL DEFAULT 'assisted_living',
  county VARCHAR(100) NOT NULL,
  state VARCHAR(2) NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE conservatorships (
  id BIGSERIAL PRIMARY KEY,
  firm_id BIGINT NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
  ward_id BIGINT NOT NULL REFERENCES wards(id) ON DELETE RESTRICT,
  lead_attorney_id BIGINT REFERENCES attorneys(id) ON DELETE SET NULL,
  case_number VARCHAR(100) NOT NULL,
  court_name VARCHAR(255) NOT NULL,
  state_code VARCHAR(2) NOT NULL,
  county_code VARCHAR(64) NOT NULL,
  fiduciary_type VARCHAR(64) NOT NULL DEFAULT 'conservator_of_estate',
  status VARCHAR(32) NOT NULL DEFAULT 'active',
  appointed_on DATE NOT NULL,
  accounting_period_start DATE NOT NULL,
  accounting_period_end DATE NOT NULL,
  restricted_account_required BOOLEAN NOT NULL DEFAULT FALSE,
  bond_waived BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (firm_id, case_number)
);

CREATE TABLE surety_bonds (
  id BIGSERIAL PRIMARY KEY,
  conservatorship_id BIGINT NOT NULL REFERENCES conservatorships(id) ON DELETE CASCADE,
  surety_company VARCHAR(255) NOT NULL,
  bond_number VARCHAR(100) NOT NULL,
  penal_sum_cents BIGINT NOT NULL,
  annual_premium_cents INTEGER NOT NULL,
  effective_on DATE NOT NULL,
  expires_on DATE NOT NULL,
  status VARCHAR(32) NOT NULL DEFAULT 'active',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE ward_assets (
  id BIGSERIAL PRIMARY KEY,
  conservatorship_id BIGINT NOT NULL REFERENCES conservatorships(id) ON DELETE CASCADE,
  asset_type VARCHAR(64) NOT NULL,
  institution_name VARCHAR(255),
  account_last4 VARCHAR(4),
  title_vesting VARCHAR(255) NOT NULL,
  current_value_cents BIGINT NOT NULL DEFAULT 0,
  is_restricted BOOLEAN NOT NULL DEFAULT FALSE,
  restricted_order_ref VARCHAR(128),
  plaid_account_id VARCHAR(128),
  valued_on DATE NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE ledger_entries (
  id BIGSERIAL PRIMARY KEY,
  conservatorship_id BIGINT NOT NULL REFERENCES conservatorships(id) ON DELETE CASCADE,
  ward_asset_id BIGINT REFERENCES ward_assets(id) ON DELETE SET NULL,
  posted_on DATE NOT NULL,
  entry_type VARCHAR(32) NOT NULL,
  schedule_code VARCHAR(16) NOT NULL,
  category VARCHAR(64) NOT NULL,
  memo TEXT NOT NULL,
  amount_cents BIGINT NOT NULL,
  debit_account VARCHAR(64) NOT NULL,
  credit_account VARCHAR(64) NOT NULL,
  receipt_attachment_key VARCHAR(255),
  reconciled BOOLEAN NOT NULL DEFAULT FALSE,
  reclassified_from VARCHAR(64),
  created_by_id BIGINT REFERENCES attorneys(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE court_deadlines (
  id BIGSERIAL PRIMARY KEY,
  conservatorship_id BIGINT NOT NULL REFERENCES conservatorships(id) ON DELETE CASCADE,
  deadline_type VARCHAR(64) NOT NULL,
  due_on DATE NOT NULL,
  filed_on DATE,
  status VARCHAR(32) NOT NULL DEFAULT 'pending',
  heir_notice_sent_at TIMESTAMPTZ,
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE accounting_packets (
  id BIGSERIAL PRIMARY KEY,
  conservatorship_id BIGINT NOT NULL REFERENCES conservatorships(id) ON DELETE CASCADE,
  period_start DATE NOT NULL,
  period_end DATE NOT NULL,
  template_key VARCHAR(128) NOT NULL,
  status VARCHAR(32) NOT NULL DEFAULT 'queued',
  total_receipts_cents BIGINT NOT NULL DEFAULT 0,
  total_disbursements_cents BIGINT NOT NULL DEFAULT 0,
  ending_balance_cents BIGINT NOT NULL DEFAULT 0,
  pdf_storage_key VARCHAR(255),
  billable_fee_cents INTEGER NOT NULL DEFAULT 0,
  error_message TEXT,
  generated_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_conservatorships_firm_status ON conservatorships (firm_id, status);
CREATE INDEX idx_ledger_entries_scope_posted ON ledger_entries (conservatorship_id, posted_on);
CREATE INDEX idx_ledger_entries_category ON ledger_entries (conservatorship_id, category);
CREATE INDEX idx_surety_bonds_expiry ON surety_bonds (conservatorship_id, expires_on, status);
CREATE INDEX idx_court_deadlines_due ON court_deadlines (status, due_on);
