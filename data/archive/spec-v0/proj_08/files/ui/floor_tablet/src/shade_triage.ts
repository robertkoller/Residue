import { h } from "preact";
import { useState, useRef } from "preact/hooks";

export interface SpectroPayload {
  batch_id: string;
  illuminant: string | null | undefined;
  observer_deg: number;
  l_star: number;
  a_star: number;
  b_star: number;
  delta_e_cmc: number;
  uv_included: boolean;
  driver_fallback_applied?: boolean;
}

export interface LocalDispenseRow {
  client_idempotency_key: string;
  batch_id: string;
  recipe_id: string;
  cert_lot_id: string;
  grams_dispensed: number;
  operator_badge: string;
  synced: number;
}

export interface WaSqliteHandle {
  exec(sql: string, params?: unknown[]): Promise<void>;
}

const SLA_DELTA_E_THRESHOLD = 1.2;
const GLOVE_DEBOUNCE_MS = 1400;

// Workaround: Win10 X-Rite USB-serial driver randomly drops D65 illuminant metadata
export function normalizeSpectroReading(raw: SpectroPayload): SpectroPayload {
  const missingIlluminant = !raw.illuminant || raw.illuminant.trim() === "";
  if (missingIlluminant && raw.observer_deg === 10) {
    return {
      ...raw,
      illuminant: "D65",
      driver_fallback_applied: true,
    };
  }
  return {
    ...raw,
    illuminant: raw.illuminant ?? "D65",
    driver_fallback_applied: false,
  };
}

export function makeIdempotencyKey(batchId: string, certLotId: string, seq: number): string {
  const bucket = Math.floor(Date.now() / GLOVE_DEBOUNCE_MS);
  return `${batchId}:${certLotId}:${seq}:${bucket}`;
}

export async function queueDispenseOffline(
  db: WaSqliteHandle,
  row: LocalDispenseRow
): Promise<void> {
  await db.exec(
    `INSERT OR IGNORE INTO local_dispense_queue
     (client_idempotency_key, batch_id, recipe_id, cert_lot_id, grams_dispensed, operator_badge, synced)
     VALUES (?, ?, ?, ?, ?, ?, 0)`,
    [
      row.client_idempotency_key,
      row.batch_id,
      row.recipe_id,
      row.cert_lot_id,
      row.grams_dispensed,
      row.operator_badge,
    ]
  );
}

export function ShadeTriagePanel(props: {
  reading: SpectroPayload;
  db: WaSqliteHandle;
  recipeId: string;
  certLotId: string;
  gramsTarget: number;
  operatorBadge: string;
}) {
  const normalized = normalizeSpectroReading(props.reading);
  const [locked, setLocked] = useState(false);
  const [statusMsg, setStatusMsg] = useState("Ready");
  const seqRef = useRef(1);

  const slaBreach = normalized.delta_e_cmc > SLA_DELTA_E_THRESHOLD;

  async function handleDispenseTap() {
    if (locked) return;
    setLocked(true);
    const key = makeIdempotencyKey(normalized.batch_id, props.certLotId, seqRef.current++);
    try {
      await queueDispenseOffline(props.db, {
        client_idempotency_key: key,
        batch_id: normalized.batch_id,
        recipe_id: props.recipeId,
        cert_lot_id: props.certLotId,
        grams_dispensed: props.gramsTarget,
        operator_badge: props.operatorBadge,
        synced: 0,
      });
      setStatusMsg(`Queued ${props.gramsTarget}g (${key})`);
    } finally {
      setTimeout(() => setLocked(false), GLOVE_DEBOUNCE_MS);
    }
  }

  return h(
    "section",
    { class: "shade-triage-card" },
    h("h3", null, `Batch ${normalized.batch_id} — dE ${normalized.delta_e_cmc.toFixed(2)}`),
    normalized.driver_fallback_applied
      ? h("p", { class: "warn-badge" }, "D65 metadata dropped by USB-serial; fallback applied")
      : null,
    slaBreach
      ? h("p", { class: "sla-alert" }, "Exceeds dE 1.20 — re-dye SLA credit eligible")
      : h("p", { class: "ok-badge" }, "Within shade tolerance"),
    h(
      "button",
      { disabled: locked, onClick: handleDispenseTap },
      locked ? "Dispense Locked (Glove Guard)" : `Dispense ${props.gramsTarget}g`
    ),
    h("small", null, statusMsg)
  );
}
