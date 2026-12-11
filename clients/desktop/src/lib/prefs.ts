// The preferences of this client: a flat map of keys, kept in local storage.
// A settings row declares its key and its default, so a product adds a
// preference with data and no code in the shell.

export type Prefs = Record<string, unknown>;

const KEY = "helyx:prefs";

export function loadPrefs(): Prefs {
  try {
    const raw = JSON.parse(localStorage.getItem(KEY) ?? "{}") as unknown;
    return raw && typeof raw === "object" && !Array.isArray(raw) ? (raw as Prefs) : {};
  } catch {
    return {};
  }
}

export function savePrefs(prefs: Prefs): void {
  try {
    localStorage.setItem(KEY, JSON.stringify(prefs));
  } catch {
    // Storage is a convenience; the app works without it.
  }
}

/** The stored value when it has the type of the default, else the default. */
export function readPref<T>(prefs: Prefs, defaults: Prefs, key: string): T {
  const fallback = defaults[key];
  const value = prefs[key];
  return (value !== undefined && typeof value === typeof fallback ? value : fallback) as T;
}

export type ThemePref = "system" | "light" | "dark";

export function resolveTheme(pref: ThemePref, systemDark: boolean): "light" | "dark" {
  return pref === "system" ? (systemDark ? "dark" : "light") : pref;
}
