// Offline-first Svelte 5 runes store for forklift operators wearing freezer gloves.
// Appends immutable bin_lot_ledger events locally and drains when dock Wi-Fi returns.

export type LedgerEventType = 'LOAD_ROOM' | 'UNLOAD_ROOM' | 'MOVE_BIN' | 'PACK_DUMP';

export interface BinLedgerEntry {
  client_tx_id: string;
  packinghouse_id: string;
  room_id: string;
  orchard_lot_id: string;
  event_type: LedgerEventType;
  bin_delta: number;
  forklift_operator_id: string;
  scanner_device_id: string;
  recorded_at: string;
}

const STORAGE_KEY = 'pomegrid_bin_lot_ledger_queue_v1';

class BinLotSyncStore {
  queue = $state<BinLedgerEntry[]>(loadInitialQueue());
  syncing = $state(false);
  lastError = $state<string | null>(null);
  online = $state(typeof navigator !== 'undefined' ? navigator.onLine : true);

  pendingCount = $derived(this.queue.length);
  pendingBinDelta = $derived(this.queue.reduce((acc, item) => acc + item.bin_delta, 0));

  constructor() {
    if (typeof window !== 'undefined') {
      window.addEventListener('online', () => {
        this.online = true;
        void this.flushQueue();
      });
      window.addEventListener('offline', () => {
        this.online = false;
      });
    }
  }

  appendEvent(input: Omit<BinLedgerEntry, 'client_tx_id' | 'recorded_at'>): BinLedgerEntry {
    const entry: BinLedgerEntry = {
      ...input,
      client_tx_id: crypto.randomUUID(),
      recorded_at: new Date().toISOString()
    };

    this.queue = [...this.queue, entry];
    persistQueue(this.queue);
    triggerGloveConfirm();

    if (this.online && !this.syncing) {
      void this.flushQueue();
    }
    return entry;
  }

  async flushQueue(): Promise<void> {
    if (this.syncing || this.queue.length === 0 || !this.online) return;
    this.syncing = true;
    this.lastError = null;

    const batch = this.queue.slice(0, 50);
    try {
      const res = await fetch('/api/v1/ledger/batch', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ entries: batch })
      });

      if (!res.ok) {
        throw new Error(`HTTP ${res.status}`);
      }

      const ackedIds = new Set(batch.map((b) => b.client_tx_id));
      this.queue = this.queue.filter((item) => !ackedIds.has(item.client_tx_id));
      persistQueue(this.queue);

      if (this.queue.length > 0) {
        this.syncing = false;
        await this.flushQueue();
        return;
      }
    } catch (err) {
      this.lastError = err instanceof Error ? err.message : 'sync_failed';
    } finally {
      this.syncing = false;
    }
  }
}

function loadInitialQueue(): BinLedgerEntry[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    return raw ? (JSON.parse(raw) as BinLedgerEntry[]) : [];
  } catch {
    return [];
  }
}

function persistQueue(queue: BinLedgerEntry[]): void {
  if (typeof localStorage === 'undefined') return;
  localStorage.setItem(STORAGE_KEY, JSON.stringify(queue));
}

function triggerGloveConfirm(): void {
  if (typeof navigator !== 'undefined' && 'vibrate' in navigator) {
    navigator.vibrate([45, 30, 45]);
  }
}

export const binLotSync = new BinLotSyncStore();
