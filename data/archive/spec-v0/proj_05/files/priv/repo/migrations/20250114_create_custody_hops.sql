-- Normalized custody chain for DOT-4L cylinders and cryogenic Dewars
-- Supports offline-first truck SQLite delta reconciliation and Sharpie lot overrides

CREATE TABLE IF NOT EXISTS custody_hops (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    distributor_id UUID NOT NULL REFERENCES distributors(id) ON DELETE CASCADE,
    cylinder_id UUID REFERENCES cylinders(id) ON DELETE SET NULL,
    milkrun_stop_id UUID REFERENCES milkrun_stops(id) ON DELETE SET NULL,
    hop_type TEXT NOT NULL CHECK (
        hop_type IN (
            'yard_fill',
            'truck_load',
            'clinic_drop',
            'clinic_pickup',
            'sharpie_override',
            'quarantine'
        )
    ),
    truck_sqlite_uuid UUID NOT NULL,
    driver_id UUID,
    sharpie_lot_fallback TEXT,
    barcode_unreadable_reason TEXT,
    needs_manual_reconcile BOOLEAN NOT NULL DEFAULT FALSE,
    reconciled_by_user_id UUID,
    reconciled_at TIMESTAMPTZ,
    gross_weight_kg NUMERIC(8, 2),
    recorded_at TIMESTAMPTZ NOT NULL,
    inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT custody_hops_sharpie_requires_lot CHECK (
        hop_type <> 'sharpie_override' OR sharpie_lot_fallback IS NOT NULL
    )
);

-- Idempotency key for depot Wi-Fi bulk route delta uploads
CREATE UNIQUE INDEX IF NOT EXISTS custody_hops_sqlite_uuid_uidx
    ON custody_hops (truck_sqlite_uuid);

-- Fast lookup for dispatcher LiveView custody timeline per cylinder
CREATE INDEX IF NOT EXISTS custody_hops_cylinder_recorded_idx
    ON custody_hops (cylinder_id, recorded_at DESC)
    WHERE cylinder_id IS NOT NULL;

-- Partial index for morning dispatcher queue of frost-damaged barcode overrides
CREATE INDEX IF NOT EXISTS custody_hops_manual_reconcile_idx
    ON custody_hops (distributor_id, recorded_at DESC)
    WHERE needs_manual_reconcile = TRUE;
