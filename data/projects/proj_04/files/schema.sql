-- Batten core relational schema (PostgreSQL 16)

CREATE TABLE surgery_centers (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name VARCHAR(160) NOT NULL,
    slug VARCHAR(80) NOT NULL UNIQUE,
    or_count SMALLINT NOT NULL CHECK (or_count > 0),
    fax_chase_enabled BOOLEAN NOT NULL DEFAULT FALSE,
    per_case_chase_fee_cents INTEGER NOT NULL DEFAULT 450,
    auto_release_cutoff_hours SMALLINT NOT NULL DEFAULT 72,
    timezone VARCHAR(64) NOT NULL DEFAULT 'America/Chicago',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE operating_rooms (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    center_id UUID NOT NULL REFERENCES surgery_centers(id) ON DELETE CASCADE,
    room_code VARCHAR(16) NOT NULL,
    specialty_focus VARCHAR(32) NOT NULL CHECK (specialty_focus IN ('ORTHO', 'OPHTHO', 'GI', 'GENERAL')),
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    UNIQUE (center_id, room_code)
);

CREATE TABLE procedure_templates (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    center_id UUID NOT NULL REFERENCES surgery_centers(id) ON DELETE CASCADE,
    cpt_code VARCHAR(10) NOT NULL,
    name VARCHAR(180) NOT NULL,
    specialty VARCHAR(32) NOT NULL,
    default_duration_min SMALLINT NOT NULL CHECK (default_duration_min > 0),
    requires_cardiac_clearance BOOLEAN NOT NULL DEFAULT FALSE,
    required_tray_codes TEXT[] NOT NULL DEFAULT '{}'
);

CREATE TABLE surgeon_blocks (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    center_id UUID NOT NULL REFERENCES surgery_centers(id) ON DELETE CASCADE,
    room_id UUID NOT NULL REFERENCES operating_rooms(id) ON DELETE CASCADE,
    surgeon_npi VARCHAR(10) NOT NULL,
    surgeon_name VARCHAR(140) NOT NULL,
    block_date DATE NOT NULL,
    start_time TIME NOT NULL,
    end_time TIME NOT NULL,
    release_status VARCHAR(24) NOT NULL DEFAULT 'HELD' CHECK (release_status IN ('HELD', 'AUTO_RELEASED', 'CLAIMED')),
    released_at TIMESTAMPTZ,
    CHECK (end_time > start_time)
);

CREATE INDEX idx_surgeon_blocks_lookup ON surgeon_blocks (center_id, block_date, room_id);

CREATE TABLE surgical_cases (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    center_id UUID NOT NULL REFERENCES surgery_centers(id) ON DELETE CASCADE,
    block_id UUID REFERENCES surgeon_blocks(id) ON DELETE SET NULL,
    room_id UUID NOT NULL REFERENCES operating_rooms(id),
    template_id UUID NOT NULL REFERENCES procedure_templates(id),
    patient_mrn VARCHAR(40) NOT NULL,
    scheduled_start TIMESTAMPTZ NOT NULL,
    estimated_duration_min SMALLINT NOT NULL,
    status VARCHAR(32) NOT NULL DEFAULT 'PENDING_CLEARANCE'
        CHECK (status IN ('PENDING_CLEARANCE', 'READY_FOR_DOS', 'IN_PREOP', 'IN_OR', 'PACU', 'DISCHARGED', 'CANCELLED')),
    anesthesia_hold BOOLEAN NOT NULL DEFAULT FALSE,
    anesthesia_hold_reason VARCHAR(240) NOT NULL DEFAULT '',
    board_sequence SMALLINT NOT NULL DEFAULT 1,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_surgical_cases_board ON surgical_cases (center_id, scheduled_start, room_id);

CREATE TABLE clearance_requirements (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    case_id UUID NOT NULL REFERENCES surgical_cases(id) ON DELETE CASCADE,
    req_type VARCHAR(32) NOT NULL CHECK (req_type IN ('CARDIAC', 'H_AND_P', 'LAB_PANEL', 'IMAGING', 'MED_RECON')),
    provider_fax VARCHAR(24) NOT NULL DEFAULT '',
    status VARCHAR(24) NOT NULL DEFAULT 'MISSING' CHECK (status IN ('MISSING', 'CHASED', 'NEEDS_TRIAGE', 'SATISFIED', 'WAIVED')),
    ocr_confidence NUMERIC(4, 3),
    needs_manual_triage BOOLEAN NOT NULL DEFAULT FALSE,
    fax_packet_id UUID,
    last_chased_at TIMESTAMPTZ,
    chase_attempts SMALLINT NOT NULL DEFAULT 0,
    satisfied_at TIMESTAMPTZ
);

CREATE INDEX idx_clearance_case_status ON clearance_requirements (case_id, status);

CREATE TABLE instrument_trays (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    center_id UUID NOT NULL REFERENCES surgery_centers(id) ON DELETE CASCADE,
    tray_code VARCHAR(32) NOT NULL,
    name VARCHAR(120) NOT NULL,
    autoclave_cooldown_min SMALLINT NOT NULL DEFAULT 45,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    UNIQUE (center_id, tray_code)
);

CREATE TABLE tray_cycles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tray_id UUID NOT NULL REFERENCES instrument_trays(id) ON DELETE CASCADE,
    case_id UUID NOT NULL REFERENCES surgical_cases(id) ON DELETE CASCADE,
    room_id UUID NOT NULL REFERENCES operating_rooms(id),
    reserved_start TIMESTAMPTZ NOT NULL,
    sterilize_ready_at TIMESTAMPTZ NOT NULL,
    cycle_status VARCHAR(24) NOT NULL DEFAULT 'RESERVED'
        CHECK (cycle_status IN ('RESERVED', 'IN_USE', 'DECONTAM', 'AUTOCLAVE', 'READY'))
);

CREATE INDEX idx_tray_cycles_window ON tray_cycles (tray_id, reserved_start, sterilize_ready_at);

CREATE OR REPLACE FUNCTION notify_board_cast() RETURNS TRIGGER AS $$
DECLARE
    payload TEXT;
BEGIN
    payload := json_build_object(
        'case_id', NEW.id,
        'room_id', NEW.room_id,
        'status', NEW.status,
        'anesthesia_hold', NEW.anesthesia_hold,
        'updated_at', NEW.updated_at
    )::text;
    PERFORM pg_notify('board_cast_' || replace(NEW.center_id::text, '-', ''), payload);
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_surgical_cases_board_cast
AFTER INSERT OR UPDATE OF status, anesthesia_hold, room_id, board_sequence ON surgical_cases
FOR EACH ROW EXECUTE FUNCTION notify_board_cast();
