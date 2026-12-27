CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE club_charters (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    club_name TEXT NOT NULL,
    organizer_email TEXT NOT NULL UNIQUE,
    charter_tier TEXT NOT NULL DEFAULT 'STANDARD_ANNUAL',
    max_guest_seats INT NOT NULL DEFAULT 64,
    hetzner_node_id TEXT NOT NULL,
    unlocked_pack_ids UUID[] NOT NULL DEFAULT '{}',
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE rolling_stock_packs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    slug TEXT NOT NULL UNIQUE,
    railroad_name TEXT NOT NULL,
    era_year INT NOT NULL,
    reporting_marks TEXT[] NOT NULL,
    price_cents INT NOT NULL
);

CREATE TABLE layouts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    club_charter_id UUID NOT NULL REFERENCES club_charters(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    jmri_panel_hash TEXT,
    default_fast_clock_ratio DOUBLE PRECISION NOT NULL DEFAULT 4.0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE track_blocks (
    id SERIAL PRIMARY KEY,
    layout_id UUID NOT NULL REFERENCES layouts(id) ON DELETE CASCADE,
    block_code TEXT NOT NULL,
    length_meters DOUBLE PRECISION NOT NULL,
    grade_percent DOUBLE PRECISION NOT NULL DEFAULT 0.0,
    is_mainline BOOLEAN NOT NULL DEFAULT TRUE,
    UNIQUE (layout_id, block_code)
);

CREATE TABLE interlocking_switches (
    id SERIAL PRIMARY KEY,
    layout_id UUID NOT NULL REFERENCES layouts(id) ON DELETE CASCADE,
    switch_code TEXT NOT NULL,
    host_block_id INT NOT NULL REFERENCES track_blocks(id),
    normal_target_block_id INT NOT NULL REFERENCES track_blocks(id),
    reverse_target_block_id INT NOT NULL REFERENCES track_blocks(id),
    is_power_operated BOOLEAN NOT NULL DEFAULT TRUE,
    UNIQUE (layout_id, switch_code)
);

CREATE TABLE industry_sidings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    layout_id UUID NOT NULL REFERENCES layouts(id) ON DELETE CASCADE,
    block_id INT NOT NULL REFERENCES track_blocks(id),
    industry_name TEXT NOT NULL,
    accepted_aar_types TEXT[] NOT NULL,
    car_capacity INT NOT NULL DEFAULT 4,
    commodity_code TEXT NOT NULL
);

CREATE TABLE operating_sessions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    layout_id UUID NOT NULL REFERENCES layouts(id) ON DELETE CASCADE,
    session_code TEXT NOT NULL,
    fast_clock_ratio DOUBLE PRECISION NOT NULL DEFAULT 4.0,
    status TEXT NOT NULL DEFAULT 'ACTIVE',
    started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    ended_at TIMESTAMPTZ
);

CREATE TABLE waybills (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    session_id UUID NOT NULL REFERENCES operating_sessions(id) ON DELETE CASCADE,
    car_reporting_mark TEXT NOT NULL,
    aar_type TEXT NOT NULL,
    commodity_code TEXT NOT NULL,
    origin_siding_id UUID NOT NULL REFERENCES industry_sidings(id),
    destination_siding_id UUID NOT NULL REFERENCES industry_sidings(id),
    cutoff_fast_clock_ms BIGINT NOT NULL,
    status TEXT NOT NULL DEFAULT 'ACTIVE'
);

CREATE TABLE track_warrants (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    session_id UUID NOT NULL REFERENCES operating_sessions(id) ON DELETE CASCADE,
    warrant_number INT NOT NULL,
    revision SMALLINT NOT NULL DEFAULT 1,
    consist_id INT NOT NULL,
    from_block_id INT NOT NULL REFERENCES track_blocks(id),
    to_block_id INT NOT NULL REFERENCES track_blocks(id),
    issued_by_callsign TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'ACTIVE',
    issued_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (session_id, warrant_number, revision)
);

CREATE TABLE session_train_sheets (
    id BIGSERIAL PRIMARY KEY,
    session_id UUID NOT NULL REFERENCES operating_sessions(id) ON DELETE CASCADE,
    event_type TEXT NOT NULL,
    payload_json JSONB NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_waybills_session_status ON waybills(session_id, status);
CREATE INDEX idx_train_sheets_session_time ON session_train_sheets(session_id, recorded_at);
