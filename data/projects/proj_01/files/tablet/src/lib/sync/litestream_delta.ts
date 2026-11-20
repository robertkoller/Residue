export type MutationKind =
  | 'manual_ph_check'
  | 'probe_calibration'
  | 'lot_receiving'
  | 'cip_washdown_log'
  | 'case_packout';

export interface FloorMutation {
  idempotencyKey: string;
  deviceId: string;
  tenantId: string;
  kind: MutationKind;
  vesselId?: string;
  payload: Record<string, unknown>;
  capturedAtIso: string;
  attempts: number;
}

export interface SyncResult {
  flushed: number;
  deferredBusy: number;
  lastCheckpointSeq: number;
}

const DB_NAME = 'crockline_floor_idb';
const STORE_MUTATIONS = 'pending_mutations';
const MAX_BATCH_SIZE = 25;
const BASE_BACKOFF_MS = 350;
const MAX_BACKOFF_MS = 18_000;

export class LitestreamDeltaSync {
  constructor(
    private readonly apiBaseUrl: string,
    private readonly deviceId: string,
    private readonly tenantId: string,
    private readonly authToken: string,
  ) {}

  async enqueueMutation(kind: MutationKind, payload: Record<string, unknown>, vesselId?: string): Promise<string> {
    const idempotencyKey = `${this.deviceId}-${Date.now()}-${crypto.randomUUID().slice(0, 8)}`;
    const item: FloorMutation = {
      idempotencyKey,
      deviceId: this.deviceId,
      tenantId: this.tenantId,
      kind,
      vesselId,
      payload,
      capturedAtIso: new Date().toISOString(),
      attempts: 0,
    };
    const db = await this.openDb();
    await this.putRecord(db, item);
    return idempotencyKey;
  }

  // Shift change (15:00 & 23:00) causes up to 15 floor tablets to reconnect and flush
  // simultaneously against a single-writer tenant SQLite file. Spread the burst
  // using deterministic device jitter + small 25-row transactions.
  async flushShiftQueue(shiftBoundaryBurst = false): Promise<SyncResult> {
    if (shiftBoundaryBurst) {
      await sleep(this.computeDeviceJitterMs(4_500));
    }

    const db = await this.openDb();
    const pending = await this.readPending(db);
    let flushed = 0;
    let deferredBusy = 0;
    let lastCheckpointSeq = 0;

    for (let i = 0; i < pending.length; i += MAX_BATCH_SIZE) {
      const chunk = pending.slice(i, i + MAX_BATCH_SIZE);
      const outcome = await this.postChunkWithBusyRetry(chunk);

      if (outcome.ok) {
        await this.deleteBatch(db, chunk.map((m) => m.idempotencyKey));
        flushed += chunk.length;
        lastCheckpointSeq = outcome.checkpointSeq;
      } else {
        deferredBusy += chunk.length;
        await this.bumpAttempts(db, chunk);
        break;
      }
    }

    return { flushed, deferredBusy, lastCheckpointSeq };
  }

  private async postChunkWithBusyRetry(chunk: FloorMutation[]): Promise<{ ok: boolean; checkpointSeq: number }> {
    const url = `${this.apiBaseUrl}/api/v1/tenants/${this.tenantId}/sync/delta`;

    for (let attempt = 0; attempt < 4; attempt++) {
      try {
        const res = await fetch(url, {
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            authorization: `Bearer ${this.authToken}`,
            'x-crockline-device': this.deviceId,
          },
          body: JSON.stringify({ device_id: this.deviceId, mutations: chunk }),
        });

        if (res.ok) {
          const body = (await res.json()) as { checkpoint_seq: number };
          return { ok: true, checkpointSeq: body.checkpoint_seq ?? 0 };
        }

        // 423 Locked / 503 Service Unavailable returned when tenant SQLite writer hits SQLITE_BUSY
        if (res.status === 423 || res.status === 503 || res.status === 409) {
          const backoff = Math.min(MAX_BACKOFF_MS, BASE_BACKOFF_MS * 2 ** attempt) + this.computeDeviceJitterMs(600);
          await sleep(backoff);
          continue;
        }
        return { ok: false, checkpointSeq: 0 };
      } catch {
        await sleep(BASE_BACKOFF_MS * (attempt + 1));
      }
    }
    return { ok: false, checkpointSeq: 0 };
  }

  private computeDeviceJitterMs(maxMs: number): number {
    let hash = 0;
    for (let i = 0; i < this.deviceId.length; i++) {
      hash = (hash * 31 + this.deviceId.charCodeAt(i)) >>> 0;
    }
    return (hash % Math.max(1, maxMs - 200)) + Math.floor(Math.random() * 200);
  }

  private openDb(): Promise<IDBDatabase> {
    return new Promise((resolve, reject) => {
      const req = indexedDB.open(DB_NAME, 2);
      req.onupgradeneeded = () => {
        const db = req.result;
        if (!db.objectStoreNames.contains(STORE_MUTATIONS)) {
          db.createObjectStore(STORE_MUTATIONS, { keyPath: 'idempotencyKey' });
        }
      };
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
  }

  private readPending(db: IDBDatabase): Promise<FloorMutation[]> {
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_MUTATIONS, 'readonly');
      const req = tx.objectStore(STORE_MUTATIONS).getAll();
      req.onsuccess = () => resolve((req.result as FloorMutation[]).sort((a, b) => a.capturedAtIso.localeCompare(b.capturedAtIso)));
      req.onerror = () => reject(req.error);
    });
  }

  private putRecord(db: IDBDatabase, item: FloorMutation): Promise<void> {
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_MUTATIONS, 'readwrite');
      tx.objectStore(STORE_MUTATIONS).put(item);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
    });
  }

  private deleteBatch(db: IDBDatabase, keys: string[]): Promise<void> {
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_MUTATIONS, 'readwrite');
      const store = tx.objectStore(STORE_MUTATIONS);
      for (const k of keys) store.delete(k);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
    });
  }

  private async bumpAttempts(db: IDBDatabase, chunk: FloorMutation[]): Promise<void> {
    for (const item of chunk) {
      await this.putRecord(db, { ...item, attempts: item.attempts + 1 });
    }
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
