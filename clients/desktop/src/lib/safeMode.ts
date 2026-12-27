// Safe mode: the app starts in the bare shell, with no product, after 2
// launches that crash before the shell is healthy, or whenever the user
// requests recovery manually (holding Shift at launch, `#safe=1`, or the
// native `Restore / Safe Mode…` menu item, #1175).

const KEY = "helyx:launches";
const MANUAL_KEY = "helyx:safe_mode_manual";
export const SAFE_AFTER = 2;
/** Stability window before a launch is marked healthy so post-mount crashes still trip safe mode. */
export const HEALTHY_DELAY_MS = 5_000;

type Store = Pick<Storage, "getItem" | "setItem"> & Partial<Pick<Storage, "removeItem">>;

/** Counts this launch. True when prior launches crashed or manual safe mode was requested. */
export function beginLaunch(store: Store): boolean {
  if (isManualSafeMode(store)) return true;
  const failed = Number(store.getItem(KEY) ?? "0") || 0;
  store.setItem(KEY, String(failed + 1));
  return failed >= SAFE_AFTER;
}

/** The shell stayed healthy past the boot window: clear the crash counter. */
export function markHealthy(store: Store): void {
  store.setItem(KEY, "0");
}

/** Persists manual safe mode so the next launch (or reload) opens in the bare shell offline. */
export function enterSafeMode(store: Store): void {
  store.setItem(MANUAL_KEY, "1");
}

/** Leaves manual safe mode and clears the crash counter. */
export function leaveSafeMode(store: Store): void {
  if (store.removeItem) store.removeItem(MANUAL_KEY);
  else store.setItem(MANUAL_KEY, "0");
  store.setItem(KEY, "0");
}

/** Whether the user explicitly requested safe mode. */
export function isManualSafeMode(store: Store): boolean {
  return store.getItem(MANUAL_KEY) === "1";
}
