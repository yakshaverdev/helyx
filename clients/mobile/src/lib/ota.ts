// Over-the-wire updates and safe mode (ADR 0015, section 8). The JS bundle
// of the app comes from the Helyx server that the phone pairs with. A bundle
// that crashes must not lock the person out: each launch counts itself before
// it runs, and a launch that stays up for 30 seconds clears the count. After
// two launches in a row that did not get healthy, the app starts in safe
// mode: the bare shell with no product, and a banner with one tap to roll
// back or to open a repair chat.

export const SAFE_AFTER = 2;
export const HEALTHY_MS = 30_000;
const LAUNCHES = "helyx.ota.failedLaunches";
export const PINNED_KEY = "helyx.ota.signingKey";

/** Encodes an optional server scope into a SecureStore-safe key matching `/^[\w.-]+$/`. */
export function pinnedKeyFor(scope?: string | null): string {
  if (!scope) return PINNED_KEY;
  const encoded = Array.from(scope)
    .map((ch) => (/^[A-Za-z0-9.-]$/.test(ch) ? ch : `_${ch.codePointAt(0)!.toString(16)}_`))
    .join("");
  return `${PINNED_KEY}.${encoded}`;
}

/** A small async key-value store (SecureStore on a device, a map in tests). */
export interface KeyValue {
  get(key: string): Promise<string | null>;
  set(key: string, value: string): Promise<void>;
}

/** The runtime of the update system (expo-updates on a device). */
export interface UpdatesRuntime {
  /** The version of the running bundle, or null for the embedded bundle. */
  currentVersion(): string | null;
  /** The runtime version that a bundle must match. */
  runtimeVersion(): string | null;
  /** False when over-the-wire updates are disabled in this build. */
  isEnabled?(): boolean;
  /** True when the app is running the embedded bundle rather than an OTA update. */
  isEmbedded?(): boolean;
  /** Downloads the newest bundle of the configured server. */
  fetchUpdate(manifest: Manifest): Promise<boolean>;
  /** Starts the JS again on the newest downloaded bundle. */
  reload(): Promise<void>;
  /** True when the next reload will use the embedded bundle. */
  prepareRollback(): Promise<boolean>;
}

/** The manifest of the newest bundle that the server offers. */
export interface Manifest {
  version: string;
  runtimeVersion: string | null;
  notes: string | null;
  /** The SHA-256 of the bundle, in lower-case hex (Helyx.MobileBundle). */
  sha256?: string;
  platform?: string;
  /** The Ed25519 signature of `version|runtimeVersion|platform|sha256`, base64url. */
  signature?: string;
  /** The Ed25519 public key of the server, base64url. */
  publicKey?: string;
  /** The path of the bundle on the server. */
  url?: string;
}

/** What the app tells the server about the running bundle. */
export type HealthStatus = "healthy" | "failed";

export type UpdateCheck =
  | { state: "current"; version: string | null }
  | { state: "available"; manifest: Manifest }
  | { state: "incompatible"; manifest: Manifest }
  | { state: "error"; reason: string };

/** Compares dotted versions part by part as numbers: -1, 0, or 1. */
export function compareVersions(a: string, b: string): number {
  const pa = a.split(/[.+-]/).map((x) => Number.parseInt(x, 10) || 0);
  const pb = b.split(/[.+-]/).map((x) => Number.parseInt(x, 10) || 0);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const d = (pa[i] ?? 0) - (pb[i] ?? 0);
    if (d) return d > 0 ? 1 : -1;
  }
  return 0;
}

/** Reads a manifest from the JSON of the server; anything else is refused. */
export function parseManifest(value: unknown): Manifest | null {
  if (typeof value !== "object" || value === null) return null;
  const v = value as Record<string, unknown>;
  if (typeof v.version !== "string" || !v.version.trim()) return null;
  const manifest: Manifest = {
    version: v.version,
    runtimeVersion: typeof v.runtimeVersion === "string" ? v.runtimeVersion : null,
    notes: typeof v.notes === "string" ? v.notes : null,
  };
  for (const key of ["sha256", "signature", "publicKey", "url", "platform"] as const) {
    const field = v[key];
    if (typeof field === "string") manifest[key] = field;
  }
  return manifest;
}

/** What a manifest means for the running bundle. */
export function checkManifest(manifest: Manifest, current: string | null, runtime: string | null): UpdateCheck {
  if (manifest.runtimeVersion && runtime && manifest.runtimeVersion !== runtime) return { state: "incompatible", manifest };
  if (current && compareVersions(manifest.version, current) <= 0) return { state: "current", version: current };
  return { state: "available", manifest };
}

/** Expo verifies the downloaded asset against this base64url SHA-256. */
export function matchesAsset(value: unknown, signed: Manifest): boolean {
  if (!signed.sha256 || !/^[a-f0-9]{64}$/.test(signed.sha256)) return false;
  const asset = value as { runtimeVersion?: string; extra?: { helyxVersion?: string }; launchAsset?: { hash?: string } };
  const bytes = signed.sha256.match(/../g)!.map((pair) => Number.parseInt(pair, 16));
  const hash = btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return asset?.runtimeVersion === signed.runtimeVersion && asset.extra?.helyxVersion === signed.version && asset.launchAsset?.hash === hash;
}

export interface OtaDeps {
  storage: KeyValue;
  updates: UpdatesRuntime;
  /** Stable identifier of the active server, used to scope the pinned signing key. */
  serverKey?: () => string | null;
  /** The manifest endpoint of the paired server, or null before a pairing. */
  manifestUrl: () => string | null;
  fetchJson: (url: string) => Promise<unknown>;
  /** The health endpoint of the paired server, or null before a pairing. */
  healthUrl?: () => string | null;
  postJson?: (url: string, body: unknown) => Promise<unknown>;
  setTimer: (fn: () => void, ms: number) => unknown;
  clearTimer: (timer: unknown) => void;
}

export interface BootState {
  safeMode: boolean;
  /** The launches before this one that did not get healthy. */
  failedLaunches: number;
}

export class OtaController {
  private timer: unknown = null;
  private deps: OtaDeps;

  constructor(deps: OtaDeps) {
    this.deps = deps;
  }

  /** Counts this launch before the product runs. Safe mode after two failed launches. */
  async boot(deferReport = false): Promise<BootState> {
    const failed = Number.parseInt((await this.deps.storage.get(LAUNCHES)) ?? "0", 10) || 0;
    await this.deps.storage.set(LAUNCHES, String(failed + 1));
    const safeMode = failed >= SAFE_AFTER;
    // Only report an OTA bundle failure to the server (never the embedded bundle).
    if (safeMode && !deferReport && !this.deps.updates.isEmbedded?.()) {
      void this.reportHealth("failed", `${failed} launches did not get healthy`);
    }
    return { safeMode, failedLaunches: failed };
  }

  /**
   * Clears the launch counter when the user leaves the app cleanly (before 30s)
   * so normal quick opens never trip safe mode or trigger a server rollback.
   */
  async markCleanBackground(): Promise<void> {
    await this.clearCount();
  }

  /** True when this build has over-the-wire updates enabled. */
  get enabled(): boolean {
    return this.deps.updates.isEnabled?.() ?? true;
  }

  private pinStorageKey(): string {
    return pinnedKeyFor(this.deps.serverKey?.());
  }

  /** Drops the pinned signing key (called when unpairing a server). */
  async clearPinnedKey(scope?: string | null): Promise<void> {
    const key = scope ? pinnedKeyFor(scope) : this.pinStorageKey();
    await this.deps.storage.set(key, "");
    if (key !== PINNED_KEY) await this.deps.storage.set(PINNED_KEY, "");
  }

  /** Clears the count once the app has stayed up for 30 seconds. */
  startHeartbeat(onHealthy?: () => void): void {
    this.stopHeartbeat();
    this.timer = this.deps.setTimer(() => {
      this.timer = null;
      void this.markHealthy().then(() => onHealthy?.());
    }, HEALTHY_MS);
  }

  stopHeartbeat(): void {
    if (this.timer !== null) this.deps.clearTimer(this.timer);
    this.timer = null;
  }

  /** Clears the count and tells the server that the bundle is good. */
  async markHealthy(): Promise<void> {
    await this.clearCount();
    void this.reportHealth("healthy");
  }

  /**
   * Tells the server the health of the running bundle (POST /mobile/health).
   * False when there is no server, no version, or no answer; it never throws.
   */
  async reportHealth(status: HealthStatus, reason?: string): Promise<boolean> {
    if (status === "failed" && this.deps.updates.isEmbedded?.()) return false;
    const url = this.deps.healthUrl?.();
    const version = this.deps.updates.currentVersion();
    if (!url || !version || !this.deps.postJson) return false;
    try {
      await this.deps.postJson(url, reason === undefined ? { version, status } : { version, status, reason });
      return true;
    } catch {
      return false;
    }
  }

  private async clearCount(): Promise<void> {
    await this.deps.storage.set(LAUNCHES, "0");
  }

  async checkForUpdate(): Promise<UpdateCheck> {
    if (!this.enabled) return { state: "error", reason: "Over-the-wire updates are not enabled in this build." };
    const url = this.deps.manifestUrl();
    if (!url) return { state: "error", reason: "Pair with a server first." };
    try {
      const manifest = parseManifest(await this.deps.fetchJson(url));
      if (!manifest) return { state: "error", reason: "The server sent no valid manifest." };
      if (manifest.publicKey) {
        const keyName = this.pinStorageKey();
        const pinned = await this.deps.storage.get(keyName);
        if (pinned && pinned !== manifest.publicKey) {
          return { state: "error", reason: "The server's signing key does not match the pinned key." };
        }
        if (!pinned) await this.deps.storage.set(keyName, manifest.publicKey);
      }
      return checkManifest(manifest, this.deps.updates.currentVersion(), this.deps.updates.runtimeVersion());
    } catch (error) {
      return { state: "error", reason: error instanceof Error ? error.message : String(error) };
    }
  }

  /** Downloads the new bundle and starts on it. */
  async applyUpdate(): Promise<boolean> {
    const check = await this.checkForUpdate();
    if (check.state !== "available") return false;
    const manifest = check.manifest;
    if (!manifest.signature || !manifest.publicKey || !manifest.sha256 || !/^[a-f0-9]{64}$/.test(manifest.sha256)) return false;
    if (!manifest.runtimeVersion || manifest.runtimeVersion !== this.deps.updates.runtimeVersion()) return false;
    if (!(await this.deps.updates.fetchUpdate(manifest))) return false;
    await this.deps.updates.reload();
    return true;
  }

  /** The one tap of the safe mode banner: back to the embedded bundle, with a clean count. */
  async rollBack(): Promise<boolean> {
    try {
      if (!(await this.deps.updates.prepareRollback())) return false;
      await this.clearCount();
      await this.deps.updates.reload();
      return true;
    } catch {
      return false;
    }
  }

  /** Leaves safe mode on the same bundle: the next launch counts from zero. */
  async leaveSafeMode(): Promise<void> {
    await this.clearCount();
    await this.deps.updates.reload();
  }
}

function originOf(host: string, port: number): string {
  const h = host.includes(":") ? `[${host}]` : host;
  return `https://${h}:${port}`;
}

/** The manifest endpoint of a server reached at `host:port`. */
export function manifestUrlOf(host: string, port: number): string {
  return `${originOf(host, port)}/mobile/manifest.json`;
}

/** The health endpoint of a server reached at `host:port`. */
export function healthUrlOf(host: string, port: number): string {
  return `${originOf(host, port)}/mobile/health`;
}
