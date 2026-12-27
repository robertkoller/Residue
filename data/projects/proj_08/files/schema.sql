CREATE EXTENSION IF NOT EXISTS "pgcrypto";

CREATE TABLE organizations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  slug TEXT NOT NULL UNIQUE,
  org_type TEXT NOT NULL CHECK (org_type IN ('youth_symphony', 'conservatory_prep', 'summer_camp')),
  billing_email TEXT NOT NULL,
  stripe_customer_id TEXT UNIQUE,
  annual_per_ensemble_cents INTEGER NOT NULL DEFAULT 48000,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE ensembles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  code TEXT NOT NULL,
  conductor_name TEXT,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (organization_id, code)
);

CREATE TABLE season_cycles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  label TEXT NOT NULL,
  starts_on DATE NOT NULL,
  ends_on DATE NOT NULL,
  runs_placement_auditions BOOLEAN NOT NULL DEFAULT true,
  audition_season_fee_cents INTEGER NOT NULL DEFAULT 15000,
  seating_locked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE musicians (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  first_name TEXT NOT NULL,
  last_name TEXT NOT NULL,
  primary_instrument TEXT NOT NULL,
  secondary_instrument TEXT,
  guardian_email TEXT,
  graduation_year INTEGER,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE blind_alias_pool (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_cycle_id UUID NOT NULL REFERENCES season_cycles(id) ON DELETE CASCADE,
  musician_id UUID NOT NULL REFERENCES musicians(id) ON DELETE CASCADE,
  instrument_code TEXT NOT NULL,
  alias_code TEXT NOT NULL,
  room_assignment TEXT,
  issued_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (season_cycle_id, alias_code),
  -- Scoped by instrument_code to avoid collisions when a student auditions on two instruments
  UNIQUE (season_cycle_id, musician_id, instrument_code)
);

CREATE TABLE audition_ballots (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_cycle_id UUID NOT NULL REFERENCES season_cycles(id) ON DELETE CASCADE,
  ensemble_id UUID NOT NULL REFERENCES ensembles(id) ON DELETE CASCADE,
  alias_id UUID NOT NULL REFERENCES blind_alias_pool(id) ON DELETE RESTRICT,
  judge_user_id UUID NOT NULL,
  instrument_code TEXT NOT NULL,
  ballot_kind TEXT NOT NULL DEFAULT 'PLACEMENT' CHECK (ballot_kind IN ('PLACEMENT', 'CHALLENGE')),
  technique_score NUMERIC(5,2) NOT NULL CHECK (technique_score >= 0 AND technique_score <= 100),
  musicianship_score NUMERIC(5,2) NOT NULL CHECK (musicianship_score >= 0 AND musicianship_score <= 100),
  sight_reading_score NUMERIC(5,2) NOT NULL CHECK (sight_reading_score >= 0 AND sight_reading_score <= 100),
  total_score NUMERIC(6,2) NOT NULL,
  notes TEXT,
  submitted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (season_cycle_id, ensemble_id, alias_id, judge_user_id, ballot_kind)
);

CREATE TABLE chair_placements (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_cycle_id UUID NOT NULL REFERENCES season_cycles(id) ON DELETE CASCADE,
  ensemble_id UUID NOT NULL REFERENCES ensembles(id) ON DELETE CASCADE,
  musician_id UUID NOT NULL REFERENCES musicians(id) ON DELETE CASCADE,
  instrument_section TEXT NOT NULL,
  chair_number INTEGER NOT NULL CHECK (chair_number > 0),
  stand_number INTEGER NOT NULL CHECK (stand_number > 0),
  stand_role TEXT NOT NULL CHECK (stand_role IN ('OUTSIDE', 'INSIDE', 'SOLO_STAND', 'SHARED_THREE')),
  is_principal BOOLEAN NOT NULL DEFAULT false,
  locked_at TIMESTAMPTZ,
  UNIQUE (season_cycle_id, ensemble_id, instrument_section, chair_number)
);

CREATE TABLE sheet_music_folders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  season_cycle_id UUID NOT NULL REFERENCES season_cycles(id) ON DELETE CASCADE,
  ensemble_id UUID NOT NULL REFERENCES ensembles(id) ON DELETE CASCADE,
  folder_number TEXT NOT NULL,
  instrument_section TEXT NOT NULL,
  part_label TEXT NOT NULL,
  assigned_musician_id UUID REFERENCES musicians(id) ON DELETE SET NULL,
  r2_manifest_key TEXT,
  bowing_stamp_version INTEGER NOT NULL DEFAULT 0,
  checked_out_at TIMESTAMPTZ,
  returned_at TIMESTAMPTZ,
  UNIQUE (season_cycle_id, ensemble_id, folder_number)
);

CREATE TABLE ensemble_billing_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  season_cycle_id UUID NOT NULL REFERENCES season_cycles(id) ON DELETE CASCADE,
  ensemble_id UUID NOT NULL REFERENCES ensembles(id) ON DELETE CASCADE,
  charge_kind TEXT NOT NULL CHECK (charge_kind IN ('ANNUAL_ENSEMBLE_SAAS', 'AUDITION_SEASON_FEE')),
  amount_cents INTEGER NOT NULL CHECK (amount_cents >= 0),
  stripe_invoice_item_id TEXT,
  recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_ballots_season_ensemble ON audition_ballots (season_cycle_id, ensemble_id);
CREATE INDEX idx_placements_ensemble_section ON chair_placements (season_cycle_id, ensemble_id, instrument_section);
CREATE INDEX idx_folders_musician ON sheet_music_folders (assigned_musician_id) WHERE assigned_musician_id IS NOT NULL;