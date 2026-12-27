PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;

CREATE TABLE IF NOT EXISTS care_circles (
    id TEXT PRIMARY KEY,
    parent_name TEXT NOT NULL,
    care_lead_member_id TEXT NOT NULL,
    plan_tier TEXT NOT NULL DEFAULT 'free' CHECK (plan_tier IN ('free', 'family_pass')),
    pass_expires_at TEXT,
    receipt_quota_used INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);

CREATE TABLE IF NOT EXISTS circle_members (
    id TEXT PRIMARY KEY,
    circle_id TEXT NOT NULL REFERENCES care_circles(id) ON DELETE CASCADE,
    display_name TEXT NOT NULL,
    email TEXT NOT NULL,
    phone_e164 TEXT,
    role TEXT NOT NULL DEFAULT 'sibling' CHECK (role IN ('care_lead', 'sibling')),
    default_split_bps INTEGER NOT NULL DEFAULT 5000,
    venmo_handle TEXT,
    zelle_contact TEXT,
    app_installed INTEGER NOT NULL DEFAULT 0,
    last_seen_at TEXT,
    UNIQUE(circle_id, email)
);

CREATE TABLE IF NOT EXISTS parent_bills (
    id TEXT PRIMARY KEY,
    circle_id TEXT NOT NULL REFERENCES care_circles(id) ON DELETE CASCADE,
    vendor_name TEXT NOT NULL,
    category TEXT NOT NULL CHECK (category IN ('utilities', 'home_aide', 'pharmacy', 'groceries', 'other')),
    typical_amount_cents INTEGER NOT NULL,
    due_day_of_month INTEGER NOT NULL CHECK (due_day_of_month BETWEEN 1 AND 28),
    autopay_by_parent INTEGER NOT NULL DEFAULT 0,
    reminder_enabled INTEGER NOT NULL DEFAULT 1,
    next_due_date TEXT NOT NULL,
    last_paid_at TEXT
);

CREATE TABLE IF NOT EXISTS expenses (
    id TEXT PRIMARY KEY,
    circle_id TEXT NOT NULL REFERENCES care_circles(id) ON DELETE CASCADE,
    paid_by_member_id TEXT NOT NULL REFERENCES circle_members(id),
    parent_bill_id TEXT REFERENCES parent_bills(id),
    merchant_name TEXT NOT NULL,
    category TEXT NOT NULL CHECK (category IN ('utilities', 'home_aide', 'pharmacy', 'groceries', 'other')),
    total_cents INTEGER NOT NULL CHECK (total_cents >= 0),
    incurred_date TEXT NOT NULL,
    receipt_image_path TEXT,
    ocr_raw_text TEXT,
    ocr_confidence REAL,
    needs_manual_review INTEGER NOT NULL DEFAULT 0,
    client_sync_id TEXT NOT NULL UNIQUE,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);

CREATE TABLE IF NOT EXISTS expense_line_items (
    id TEXT PRIMARY KEY,
    expense_id TEXT NOT NULL REFERENCES expenses(id) ON DELETE CASCADE,
    description TEXT NOT NULL,
    amount_cents INTEGER NOT NULL,
    ocr_line_index INTEGER NOT NULL,
    is_tax_or_tip INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS split_overrides (
    id TEXT PRIMARY KEY,
    circle_id TEXT NOT NULL REFERENCES care_circles(id) ON DELETE CASCADE,
    category TEXT NOT NULL CHECK (category IN ('utilities', 'home_aide', 'pharmacy', 'groceries', 'other')),
    member_id TEXT NOT NULL REFERENCES circle_members(id) ON DELETE CASCADE,
    split_bps INTEGER NOT NULL CHECK (split_bps BETWEEN 0 AND 10000),
    effective_from TEXT NOT NULL,
    note TEXT,
    UNIQUE(circle_id, category, member_id, effective_from)
);

CREATE TABLE IF NOT EXISTS monthly_settlements (
    id TEXT PRIMARY KEY,
    circle_id TEXT NOT NULL REFERENCES care_circles(id) ON DELETE CASCADE,
    billing_month TEXT NOT NULL,
    from_member_id TEXT NOT NULL REFERENCES circle_members(id),
    to_member_id TEXT NOT NULL REFERENCES circle_members(id),
    amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'nudged', 'settled')),
    settled_at TEXT,
    settlement_method TEXT CHECK (settlement_method IN ('venmo', 'zelle', 'check', 'other')),
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
);

CREATE TABLE IF NOT EXISTS nudge_logs (
    id TEXT PRIMARY KEY,
    settlement_id TEXT REFERENCES monthly_settlements(id) ON DELETE CASCADE,
    parent_bill_id TEXT REFERENCES parent_bills(id) ON DELETE CASCADE,
    member_id TEXT NOT NULL REFERENCES circle_members(id) ON DELETE CASCADE,
    channel TEXT NOT NULL CHECK (channel IN ('push', 'sms', 'email')),
    sent_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    delivery_status TEXT NOT NULL DEFAULT 'queued'
);

CREATE INDEX IF NOT EXISTS idx_expenses_circle_date ON expenses(circle_id, incurred_date);
CREATE INDEX IF NOT EXISTS idx_settlements_circle_month ON monthly_settlements(circle_id, billing_month);
CREATE INDEX IF NOT EXISTS idx_parent_bills_due ON parent_bills(next_due_date, reminder_enabled);
