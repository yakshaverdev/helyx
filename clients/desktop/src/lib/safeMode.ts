// Safe mode: the app starts in the bare shell, with no product, after 2
// launches that crash before the shell is healthy (`CONTEXT.md`).

const KEY = "helyx:launches";
export const SAFE_AFTER = 2;

type Store = Pick<Storage, "getItem" | "setItem">;

/** Counts this launch. True when the launches before it did not get healthy. */
export function beginLaunch(store: Store): boolean {
  const failed = Number(store.getItem(KEY) ?? "0") || 0;
  store.setItem(KEY, String(failed + 1));
  return failed >= SAFE_AFTER;
}

/** The shell drew its first snapshot: the launch is healthy. */
export function markHealthy(store: Store): void {
  store.setItem(KEY, "0");
}
