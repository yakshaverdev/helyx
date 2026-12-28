// Runtime evaluator, trust store, and per-bundle crash guard for Desktop
// product UI bundles served by `product.ui`.

import type { Product } from "../shell/regions";
import { resolveHostModule, type HostRequire } from "./productHost";
import type { ActiveServer } from "./types";

const TRUST_STORAGE_KEY = "helyx:trusted_remote_ui:v1";
const CRASH_STORAGE_KEY = "helyx:bundle_crashes:v1";
const PRODUCT_STYLE_ATTR = "data-helyx-product-css";
const MAX_TRUSTED_ENTRIES = 64;
const MAX_CRASH_ENTRIES = 64;
export const MAX_BUNDLE_FAILURES = 2;

type Store = Pick<Storage, "getItem" | "setItem"> & Partial<Pick<Storage, "removeItem">>;
type FactoryFn = (
  require: HostRequire,
  module: { exports: Record<string, unknown> },
  exports: Record<string, unknown>,
) => void;

let loadSeq = 0;

/**
 * Evaluates a CommonJS product UI bundle compiled by `esbuild --format=cjs`
 * without `eval` or `new Function`, using an external `blob:` `<script>` URL.
 *
 * Packaged Tauri apps inject `'sha256-...'` hashes for static assets into
 * `script-src`, which causes browsers/WKWebView to ignore `'unsafe-inline'`
 * per CSP Level 2+. Loading from a `blob:` script URL remains allowed under
 * `script-src 'self' 'unsafe-inline' blob:`.
 */
export async function evaluateProductBundle(
  js: string,
  sha: string,
  hostRequire: HostRequire = resolveHostModule,
): Promise<Product> {
  const factory = await compileFactory(js, sha);
  const mod: { exports: Record<string, unknown> } = { exports: {} };
  factory(hostRequire, mod, mod.exports);
  const raw = mod.exports.product ?? mod.exports.default;
  return validateProduct(raw);
}

function compileFactory(js: string, sha: string): Promise<FactoryFn> {
  const safeSha = sha.replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 16) || "bundle";
  const slot = `__helyx_product_factory_${++loadSeq}_${Date.now().toString(36)}`;

  if (typeof document === "undefined" || !document.head) {
    return Promise.reject(new Error("cannot evaluate product UI without a document host"));
  }

  const hostWindow = (document.defaultView ?? globalThis) as unknown as Record<string, unknown>;
  const wrapped =
    `window[${JSON.stringify(slot)}]=function(require,module,exports){\n` +
    js +
    `\n//# sourceURL=helyx-product://${safeSha}.js\n};`;

  const blob = new Blob([wrapped], { type: "text/javascript" });
  const url = URL.createObjectURL(blob);
  const script = document.createElement("script");
  script.src = url;

  return new Promise<FactoryFn>((resolve, reject) => {
    const finish = () => {
      script.onload = null;
      script.onerror = null;
      script.remove();
      URL.revokeObjectURL(url);
    };

    script.onload = () => {
      const factory = hostWindow[slot];
      delete hostWindow[slot];
      finish();
      if (typeof factory !== "function") {
        reject(new Error("product UI bundle failed to parse"));
      } else {
        resolve(factory as FactoryFn);
      }
    };

    script.onerror = () => {
      delete hostWindow[slot];
      finish();
      reject(new Error("product UI bundle failed to load"));
    };

    document.head.appendChild(script);
  });
}

/** Validates the minimal runtime shape of an exported `Product`. */
export function validateProduct(raw: unknown): Product {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("product UI bundle must export `product` as an object");
  }
  const obj = raw as Record<string, unknown>;
  if (typeof obj.id !== "string" || obj.id.trim() === "") {
    throw new Error("exported `product` must have a non-empty string `id`");
  }
  if (typeof obj.name !== "string" || obj.name.trim() === "") {
    throw new Error("exported `product` must have a non-empty string `name`");
  }
  if (obj.workspace !== undefined && obj.workspace !== "canvas" && obj.workspace !== "threads") {
    throw new Error('exported `product.workspace` must be "canvas" or "threads"');
  }
  if (obj.screens !== undefined && !Array.isArray(obj.screens)) {
    throw new Error("exported `product.screens` must be an array");
  }
  if (Array.isArray(obj.screens)) {
    for (const screen of obj.screens) {
      if (!screen || typeof screen !== "object") {
        throw new Error("each screen contribution must be an object");
      }
      const s = screen as Record<string, unknown>;
      if (
        typeof s.id !== "string" ||
        s.id === "" ||
        typeof s.title !== "string" ||
        typeof s.component !== "function"
      ) {
        throw new Error("each screen must have string `id`, string `title`, and function `component`");
      }
    }
  }
  return obj as unknown as Product;
}

/** Mounts or replaces the single managed `<style>` element for product CSS. */
export function applyProductCss(css: string | null | undefined): void {
  if (typeof document === "undefined" || !document.head) return;
  const existing = document.head.querySelector(`style[${PRODUCT_STYLE_ATTR}]`);
  if (!css) {
    existing?.remove();
    return;
  }
  const style = existing ?? document.createElement("style");
  style.setAttribute(PRODUCT_STYLE_ATTR, "1");
  style.textContent = css;
  if (!existing) document.head.appendChild(style);
}

// ---------------------------------------------------------------------------
// Per-server remote UI trust (bound to pinned server name + SPKI pin)
// ---------------------------------------------------------------------------

export function remoteTrustKey(server: ActiveServer): string | null {
  if (server.kind !== "paired") return null;
  const pin = server.pin?.trim();
  if (!pin) return null;
  return `${server.name}:${pin}`;
}

export function isServerUiTrusted(store: Store | null, server: ActiveServer): boolean {
  if (server.kind === "local") return true;
  const key = remoteTrustKey(server);
  if (!key || !store) return false;
  return readStringList(store, TRUST_STORAGE_KEY).includes(key);
}

export function trustServerUi(store: Store | null, server: ActiveServer): boolean {
  const key = remoteTrustKey(server);
  if (!key || !store) return false;
  const list = readStringList(store, TRUST_STORAGE_KEY).filter((k) => k !== key);
  list.push(key);
  writeJson(store, TRUST_STORAGE_KEY, list.slice(-MAX_TRUSTED_ENTRIES));
  return true;
}

export function revokeServerUiTrust(store: Store | null, server: ActiveServer): void {
  const key = remoteTrustKey(server);
  if (!key || !store) return;
  const list = readStringList(store, TRUST_STORAGE_KEY).filter((k) => k !== key);
  writeJson(store, TRUST_STORAGE_KEY, list);
}

// ---------------------------------------------------------------------------
// Per-(server, bundle sha) crash counter so one poison bundle never crash-loops
// ---------------------------------------------------------------------------

function crashEntryKey(scopeKey: string, sha: string): string {
  return `${scopeKey}::${sha}`;
}

export function isBundleBlocked(store: Store | null, scopeKey: string, sha: string): boolean {
  if (!store || !sha) return false;
  const counts = readCountMap(store, CRASH_STORAGE_KEY);
  return (counts[crashEntryKey(scopeKey, sha)] ?? 0) >= MAX_BUNDLE_FAILURES;
}

export function recordBundleAttempt(store: Store | null, scopeKey: string, sha: string): number {
  if (!store || !sha) return 1;
  const counts = readCountMap(store, CRASH_STORAGE_KEY);
  const k = crashEntryKey(scopeKey, sha);
  const next = (counts[k] ?? 0) + 1;
  counts[k] = next;
  writeTrimmedCounts(store, CRASH_STORAGE_KEY, counts);
  return next;
}

/** Releases one in-flight launch attempt on a clean unmount/disconnect without crashing. */
export function releaseBundleAttempt(store: Store | null, scopeKey: string, sha: string): void {
  if (!store || !sha) return;
  const counts = readCountMap(store, CRASH_STORAGE_KEY);
  const k = crashEntryKey(scopeKey, sha);
  const cur = counts[k] ?? 0;
  if (cur <= 1) {
    if (k in counts) {
      delete counts[k];
      writeTrimmedCounts(store, CRASH_STORAGE_KEY, counts);
    }
  } else {
    counts[k] = cur - 1;
    writeTrimmedCounts(store, CRASH_STORAGE_KEY, counts);
  }
}

export function clearBundleFailures(store: Store | null, scopeKey: string, sha: string): void {
  if (!store || !sha) return;
  const counts = readCountMap(store, CRASH_STORAGE_KEY);
  const k = crashEntryKey(scopeKey, sha);
  if (k in counts) {
    delete counts[k];
    writeTrimmedCounts(store, CRASH_STORAGE_KEY, counts);
  }
}

function readStringList(store: Store, key: string): string[] {
  try {
    const parsed = JSON.parse(store.getItem(key) ?? "[]") as unknown;
    return Array.isArray(parsed) ? parsed.filter((v): v is string => typeof v === "string") : [];
  } catch {
    return [];
  }
}

function readCountMap(store: Store, key: string): Record<string, number> {
  try {
    const parsed = JSON.parse(store.getItem(key) ?? "{}") as unknown;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const out: Record<string, number> = {};
    for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
      if (typeof v === "number" && Number.isFinite(v) && v > 0) out[k] = v;
    }
    return out;
  } catch {
    return {};
  }
}

function writeTrimmedCounts(store: Store, key: string, counts: Record<string, number>): void {
  const entries = Object.entries(counts);
  const trimmed =
    entries.length > MAX_CRASH_ENTRIES ? Object.fromEntries(entries.slice(-MAX_CRASH_ENTRIES)) : counts;
  writeJson(store, key, trimmed);
}

function writeJson(store: Store, key: string, value: unknown): void {
  try {
    store.setItem(key, JSON.stringify(value));
  } catch {
    // Ignore storage quota / private mode failures.
  }
}
