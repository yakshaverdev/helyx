// Per-surface crash/hang ledger for Desktop Web Surfaces.
//
// Tracks launch attempts per `(scopeKey, screenId, rev)` in `localStorage`.
// If a surface crashes or hangs the renderer twice before reaching `HEALTHY_DELAY_MS`,
// subsequent launches skip mounting that revision and offer a manual retry until
// the user retries or a new `rev` arrives.

const LEDGER_KEY = "helyx:surface_failures:v1";
const MAX_ENTRIES = 64;
export const SURFACE_FAIL_LIMIT = 2;

type LedgerStore = Pick<Storage, "getItem" | "setItem"> & Partial<Pick<Storage, "removeItem">>;

interface FailureMap {
  [key: string]: number;
}

function ledgerEntryKey(scopeKey: string, screenId: string, rev: string): string {
  return `${scopeKey}\u0000${screenId}\u0000${rev}`;
}

function readLedger(store: LedgerStore | null): FailureMap {
  if (!store) return {};
  try {
    const raw = store.getItem(LEDGER_KEY);
    if (!raw) return {};
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const out: FailureMap = {};
    for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
      if (typeof v === "number" && Number.isFinite(v) && v > 0) out[k] = Math.floor(v);
    }
    return out;
  } catch {
    return {};
  }
}

function writeLedger(store: LedgerStore | null, map: FailureMap): void {
  if (!store) return;
  try {
    const entries = Object.entries(map);
    const trimmed =
      entries.length > MAX_ENTRIES ? Object.fromEntries(entries.slice(-MAX_ENTRIES)) : map;
    store.setItem(LEDGER_KEY, JSON.stringify(trimmed));
  } catch {
    // Ignore storage quota / private-mode failures.
  }
}

/** Returns true when `(scopeKey, screenId, rev)` hit the crash/hang limit. */
export function isSurfaceBlocked(
  store: LedgerStore | null,
  scopeKey: string,
  screenId: string,
  rev: string,
): boolean {
  if (!scopeKey || !screenId || !rev) return false;
  const map = readLedger(store);
  return (map[ledgerEntryKey(scopeKey, screenId, rev)] ?? 0) >= SURFACE_FAIL_LIMIT;
}

/** Records a launch attempt before mounting the surface iframe. */
export function recordSurfaceAttempt(
  store: LedgerStore | null,
  scopeKey: string,
  screenId: string,
  rev: string,
): void {
  if (!scopeKey || !screenId || !rev) return;
  const map = readLedger(store);
  const key = ledgerEntryKey(scopeKey, screenId, rev);
  map[key] = (map[key] ?? 0) + 1;
  writeLedger(store, map);
}

/** Releases an un-crashed in-flight attempt on clean unmount/navigation/rev swap. */
export function releaseSurfaceAttempt(
  store: LedgerStore | null,
  scopeKey: string,
  screenId: string,
  rev: string,
): void {
  if (!scopeKey || !screenId || !rev) return;
  const map = readLedger(store);
  const key = ledgerEntryKey(scopeKey, screenId, rev);
  const next = (map[key] ?? 0) - 1;
  if (next <= 0) delete map[key];
  else map[key] = next;
  writeLedger(store, map);
}

/** Clears failure history for a surface revision after healthy stability or manual retry. */
export function clearSurfaceFailures(
  store: LedgerStore | null,
  scopeKey: string,
  screenId: string,
  rev: string,
): void {
  if (!scopeKey || !screenId || !rev) return;
  const map = readLedger(store);
  const key = ledgerEntryKey(scopeKey, screenId, rev);
  if (key in map) {
    delete map[key];
    writeLedger(store, map);
  }
}
