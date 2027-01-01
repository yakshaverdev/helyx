// Over-the-wire updates and safe mode. The JS bundle
// of the app comes from the Helyx server that the phone pairs with. A bundle
// that crashes must not lock the person out: each launch counts itself before
// it runs, and a launch that stays up for 30 seconds clears the count. After
// two launches in a row that did not get healthy, the app starts in safe
// mode: the bare shell with no product, and a banner with one tap to roll
// back or to open a repair chat.

export const SAFE_AFTER = 2;
export const HEALTHY_MS = 30_000;
const LAUNCHES = "helyx.ota.failedLaunches";
const ATTEMPTED = "helyx.ota.attemptedVersion";
const INSTALLED = "helyx.ota.installedVersion";
const PENDING_FAILURE = "helyx.ota.pendingFailure";
const SERVER_GEN = "helyx.ota.serverGen";
const LOCAL_MIGRATED = "helyx.ota.localMigrated";
export const PINNED_KEY = "helyx.ota.signingKey";

interface ScopedVersion {
  v: string;
  s: string | null;
}

function encodeScoped(version: string, scope: string | null): string {
  return JSON.stringify({ v: version, s: scope });
}

function parseScoped(raw: string | null): ScopedVersion | null {
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (
      typeof parsed === "object" &&
      parsed !== null &&
      typeof (parsed as { v?: unknown }).v === "string" &&
      (parsed as { v: string }).v.length > 0
    ) {
      const s = (parsed as { s?: unknown }).s;
      return { v: (parsed as { v: string }).v, s: typeof s === "string" && s.length > 0 ? s : null };
    }
  } catch {
    // Ignore malformed or legacy unattributed values so they never leak across servers.
  }
  return null;
}

/** Clears per-server OTA tracking state and advances server generation when unpairing or replacing a server. */
export async function clearOtaServerState(storage: KeyValue): Promise<void> {
  const prevGen = Number.parseInt((await storage.get(SERVER_GEN).catch(() => null)) ?? "0", 10) || 0;
  await storage.set(SERVER_GEN, String(prevGen + 1)).catch(() => {});
  await storage.set(ATTEMPTED, "").catch(() => {});
  await storage.set(INSTALLED, "").catch(() => {});
  await storage.set(PENDING_FAILURE, "").catch(() => {});
}

/**
 * One-shot, durable migration of legacy OTA signing pins (`local:<host>` ->
 * `local:<host>:<port>`, or `paired:<name>` -> `paired:pin:<pin>`) and scoped
 * version records. Deletes each legacy key after durable copy so no future
 * server can inherit an old pin. Returns `false` if any storage write fails.
 */
export async function migrateLegacyOtaScopes(
  storage: KeyValue,
  migrations: ReadonlyArray<{ oldScope: string; newScope: string }>,
  opts?: { force?: boolean },
): Promise<boolean> {
  if (!opts?.force) {
    try {
      if ((await storage.get(LOCAL_MIGRATED)) === "1") return true;
    } catch {
      return false;
    }
  }
  const active = migrations.filter((m) => m.oldScope && m.newScope && m.oldScope !== m.newScope);
  if (active.length === 0) {
    try {
      await storage.set(LOCAL_MIGRATED, "1");
      return true;
    } catch {
      return false;
    }
  }
  try {
    // Share the 3 version-record reads once across all entries.
    const fields = [ATTEMPTED, INSTALLED, PENDING_FAILURE] as const;
    const records = new Map<string, ScopedVersion | null>();
    for (const field of fields) {
      records.set(field, parseScoped(await storage.get(field)));
    }
    for (const { oldScope, newScope } of active) {
      const oldKey = pinnedKeyFor(oldScope);
      const newKey = pinnedKeyFor(newScope);
      const [oldPin, newPin] = await Promise.all([storage.get(oldKey), storage.get(newKey)]);
      if (oldPin) {
        if (!newPin) await storage.set(newKey, oldPin);
        await storage.set(oldKey, "");
      }
      for (const field of fields) {
        const parsed = records.get(field);
        if (parsed && parsed.s === oldScope) {
          const updated: ScopedVersion = { v: parsed.v, s: newScope };
          await storage.set(field, encodeScoped(updated.v, updated.s));
          records.set(field, updated);
        }
      }
    }
    await storage.set(LOCAL_MIGRATED, "1");
    return true;
  } catch {
    return false;
  }
}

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
  /** True when the next reload will use the embedded bundle. Pass `force: true` to discard a staged update even on an embedded launch. */
  prepareRollback(force?: boolean): Promise<boolean>;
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

/** Strict SemVer 2.0 pattern matching `Helyx.MobileBundle.valid_version?/1`. */
const SEMVER_RE =
  /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;

/** True when `version` matches the SemVer 2.0 grammar enforced by `Helyx.MobileBundle`. */
export function isValidVersion(version: string): boolean {
  return version.length > 0 && version.length <= 64 && SEMVER_RE.test(version);
}

function splitSemver(v: string): { core: string[]; pre: string[] } {
  const withoutBuild = v.split("+")[0] ?? v;
  const dash = withoutBuild.indexOf("-");
  const coreStr = dash === -1 ? withoutBuild : withoutBuild.slice(0, dash);
  const preStr = dash === -1 ? "" : withoutBuild.slice(dash + 1);
  const core = coreStr.split(".").map((x) => (/^\d+$/.test(x) ? x : "0"));
  const pre = preStr ? preStr.split(".") : [];
  return { core, pre };
}

function compareNumeric(a: string, b: string): number {
  const na = a.replace(/^0+(?=\d)/, "");
  const nb = b.replace(/^0+(?=\d)/, "");
  if (na.length !== nb.length) return na.length > nb.length ? 1 : -1;
  if (na === nb) return 0;
  return na > nb ? 1 : -1;
}

/** Compares SemVer 2.0 versions (-1, 0, or 1): release > prerelease, build metadata ignored, arbitrary-precision integers. */
export function compareVersions(a: string, b: string): number {
  const pa = splitSemver(a);
  const pb = splitSemver(b);
  for (let i = 0; i < Math.max(pa.core.length, pb.core.length); i++) {
    const d = compareNumeric(pa.core[i] ?? "0", pb.core[i] ?? "0");
    if (d) return d;
  }
  if (pa.pre.length === 0 && pb.pre.length === 0) return 0;
  if (pa.pre.length === 0) return 1;
  if (pb.pre.length === 0) return -1;
  const len = Math.min(pa.pre.length, pb.pre.length);
  for (let i = 0; i < len; i++) {
    const ia = pa.pre[i];
    const ib = pb.pre[i];
    if (ia === ib) continue;
    const na = /^\d+$/.test(ia);
    const nb = /^\d+$/.test(ib);
    if (na && nb) return compareNumeric(ia, ib);
    if (na !== nb) return na ? -1 : 1;
    return ia > ib ? 1 : -1;
  }
  if (pa.pre.length === pb.pre.length) return 0;
  return pa.pre.length > pb.pre.length ? 1 : -1;
}

/** Reads a manifest from the JSON of the server; anything else is refused. */
export function parseManifest(value: unknown): Manifest | null {
  if (typeof value !== "object" || value === null) return null;
  const v = value as Record<string, unknown>;
  if (typeof v.version !== "string" || !isValidVersion(v.version)) return null;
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
  /** Pending legacy OTA signing-key scope for this exact server if boot migration failed transiently. */
  legacyServerKey?: () => string | null;
  /** The manifest endpoint of the paired server, or null before a pairing. */
  manifestUrl: () => string | null;
  fetchJson: (url: string) => Promise<unknown>;
  /** Verifies a manifest's Ed25519 signature (`version|runtimeVersion|platform|sha256`). */
  verifySignature?: (publicKey: string, message: string, signature: string) => boolean;
  /** Whether a paired server is available to receive bundle health reports. */
  canReportHealth?: () => boolean;
  /** Sends a bundle health report to the server over the authenticated wire. */
  sendHealth?: (body: { version: string; status: HealthStatus; reason?: string }) => Promise<unknown>;
  setTimer: (fn: () => void, ms: number) => unknown;
  clearTimer: (timer: unknown) => void;
}

export interface BootState {
  safeMode: boolean;
  /** The launches before this one that did not get healthy. */
  failedLaunches: number;
  /** An attempted OTA version that rolled back early before first render, if any. */
  failedVersion?: string | null;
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

    // Detect an OTA bundle that crashed before first render and fell back early,
    // or attribute the newly running OTA bundle to the server that served it.
    const attempted = parseScoped(await this.deps.storage.get(ATTEMPTED));
    if (attempted) await this.deps.storage.set(ATTEMPTED, "");
    const running = this.deps.updates.currentVersion();
    const isEmbedded = Boolean(this.deps.updates.isEmbedded?.());
    let failedVersion: string | null = null;
    if (attempted) {
      if (!isEmbedded && running === attempted.v) {
        await this.deps.storage.set(INSTALLED, encodeScoped(attempted.v, attempted.s));
      } else if (running !== attempted.v) {
        failedVersion = attempted.v;
        await this.deps.storage.set(PENDING_FAILURE, encodeScoped(attempted.v, attempted.s));
        if (!deferReport) void this.reportPendingFailure();
      }
    } else if (isEmbedded) {
      await this.deps.storage.set(INSTALLED, "");
    }

    const safeMode = failed >= SAFE_AFTER;
    // Only report an OTA bundle failure to the server (never the embedded bundle).
    if (safeMode && !deferReport && !isEmbedded) {
      void this.reportHealth("failed", `${failed} launches did not get healthy`);
    }
    return { safeMode, failedLaunches: failed, failedVersion };
  }

  /** Active running bundle version, or null when unavailable. */
  get currentVersion(): string | null {
    return this.deps.updates.currentVersion();
  }

  /** Reports any queued early-crash or offline-rollback failure to its source server once connected. */
  async reportPendingFailure(): Promise<boolean> {
    const pending = parseScoped(await this.deps.storage.get(PENDING_FAILURE));
    if (!pending) return false;
    if (!this.enabled || !this.deps.canReportHealth?.() || !this.deps.sendHealth) return false;
    if (this.deps.serverKey) {
      const scope = this.deps.serverKey();
      if (!scope || pending.s !== scope) return false;
    }
    try {
      await this.deps.sendHealth({ version: pending.v, status: "failed", reason: "Launch failed or rolled back" });
      await this.deps.storage.set(PENDING_FAILURE, "");
      return true;
    } catch (error) {
      const msg = error instanceof Error ? error.message : String(error);
      if (/\bnot_found\b|unknown bundle/i.test(msg)) {
        await this.deps.storage.set(PENDING_FAILURE, "");
        return true;
      }
      return false;
    }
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
   * Tells the server the health of the running OTA bundle over the authenticated wire.
   * Suppressed for embedded launches, OTA-disabled builds, or bundles installed from a
   * different server. Never throws.
   */
  async reportHealth(status: HealthStatus, reason?: string): Promise<boolean> {
    if (!this.enabled || this.deps.updates.isEmbedded?.()) return false;
    const version = this.deps.updates.currentVersion();
    if (!this.deps.canReportHealth?.() || !version || !this.deps.sendHealth) return false;
    if (this.deps.serverKey) {
      const scope = this.deps.serverKey();
      const installed = parseScoped(await this.deps.storage.get(INSTALLED));
      if (!scope || !installed || installed.v !== version || installed.s !== scope) return false;
    }
    try {
      await this.deps.sendHealth(reason === undefined ? { version, status } : { version, status, reason });
      return true;
    } catch {
      return false;
    }
  }

  private async clearCount(): Promise<void> {
    await this.deps.storage.set(LAUNCHES, "0");
  }

  private async serverIdentity(): Promise<{ scope: string | null; legacyScope: string | null; gen: string; stable: boolean }> {
    const scopeBefore = this.deps.serverKey?.() ?? null;
    const legacyBefore = this.deps.legacyServerKey?.() ?? null;
    const gen = (await this.deps.storage.get(SERVER_GEN)) ?? "0";
    const scopeAfter = this.deps.serverKey?.() ?? null;
    const legacyAfter = this.deps.legacyServerKey?.() ?? null;
    const stable = scopeBefore === scopeAfter && legacyBefore === legacyAfter;
    return {
      scope: scopeAfter,
      legacyScope: legacyAfter,
      gen,
      stable,
    };
  }

  private async sameServer(expected: { scope: string | null; legacyScope: string | null; gen: string; stable: boolean }): Promise<boolean> {
    if (!expected.stable) return false;
    const now = await this.serverIdentity();
    return now.stable && now.scope === expected.scope && now.gen === expected.gen;
  }

  async checkForUpdate(): Promise<UpdateCheck> {
    if (!this.enabled) return { state: "error", reason: "Over-the-wire updates are not enabled in this build." };
    const url = this.deps.manifestUrl();
    if (!url) return { state: "error", reason: "Pair with a server first." };
    const start = await this.serverIdentity();
    try {
      const manifest = parseManifest(await this.deps.fetchJson(url));
      if (!(await this.sameServer(start))) {
        return { state: "error", reason: "The paired server changed during update check." };
      }
      if (!manifest) return { state: "error", reason: "The server sent no valid manifest." };
      if (this.deps.verifySignature) {
        if (!manifest.publicKey || !manifest.signature || !manifest.runtimeVersion || !manifest.platform || !manifest.sha256) {
          return { state: "error", reason: "The server sent an unsigned manifest." };
        }
        const message = manifestSigningMessage(manifest);
        if (!this.deps.verifySignature(manifest.publicKey, message, manifest.signature)) {
          return { state: "error", reason: "The server's manifest signature is not valid." };
        }
      }
      if (manifest.publicKey) {
        const keyName = pinnedKeyFor(start.scope);
        let pinned = await this.deps.storage.get(keyName);
        if (!(await this.sameServer(start))) {
          return { state: "error", reason: "The paired server changed during update check." };
        }
        if (!pinned && start.scope && start.legacyScope && start.legacyScope !== start.scope) {
          const legacyKey = pinnedKeyFor(start.legacyScope);
          let legacyPin: string | null = null;
          try {
            legacyPin = await this.deps.storage.get(legacyKey);
          } catch {
            return { state: "error", reason: "Could not migrate legacy OTA signing key." };
          }
          if (!(await this.sameServer(start))) {
            return { state: "error", reason: "The paired server changed during update check." };
          }
          if (legacyPin) {
            try {
              await this.deps.storage.set(keyName, legacyPin);
              await this.deps.storage.set(legacyKey, "");
              pinned = legacyPin;
            } catch {
              return { state: "error", reason: "Could not migrate legacy OTA signing key." };
            }
          }
        }
        if (pinned && pinned !== manifest.publicKey) {
          return { state: "error", reason: "The server's signing key does not match the pinned key." };
        }
        if (!pinned) {
          if (!(await this.sameServer(start))) {
            return { state: "error", reason: "The paired server changed during update check." };
          }
          await this.deps.storage.set(keyName, manifest.publicKey);
        }
      }
      return checkManifest(manifest, this.deps.updates.currentVersion(), this.deps.updates.runtimeVersion());
    } catch (error) {
      return { state: "error", reason: error instanceof Error ? error.message : String(error) };
    }
  }

  /** Downloads the new bundle and starts on it. */
  async applyUpdate(): Promise<boolean> {
    const start = await this.serverIdentity();
    const check = await this.checkForUpdate();
    if (check.state !== "available") return false;
    if (!(await this.sameServer(start))) return false;
    const manifest = check.manifest;
    if (!manifest.signature || !manifest.publicKey || !manifest.sha256 || !/^[a-f0-9]{64}$/.test(manifest.sha256)) return false;
    if (!manifest.runtimeVersion || manifest.runtimeVersion !== this.deps.updates.runtimeVersion()) return false;
    if (!(await this.deps.updates.fetchUpdate(manifest))) return false;
    if (!(await this.sameServer(start))) {
      const rolledBack = await this.deps.updates.prepareRollback(true);
      if (!rolledBack) {
        throw new Error("The paired server changed during download and the staged update could not be rolled back.");
      }
      return false;
    }
    // Clear the launch counter so an intentional update reload starts fresh,
    // and record the attempted version + captured source server scope so an
    // early crash fallback or later health report is attributed strictly to it.
    await this.clearCount();
    await this.deps.storage.set(ATTEMPTED, encodeScoped(manifest.version, start.scope));
    await this.deps.updates.reload();
    return true;
  }

  /** The one tap of the safe mode banner: back to the embedded bundle, with a clean count. */
  async rollBack(): Promise<boolean> {
    try {
      const current = this.deps.updates.currentVersion();
      if (current && this.enabled && !this.deps.updates.isEmbedded?.()) {
        const installed = parseScoped(await this.deps.storage.get(INSTALLED));
        const scope = installed?.v === current ? installed.s : (this.deps.serverKey?.() ?? null);
        if (!this.deps.serverKey || (installed?.v === current && scope)) {
          await this.deps.storage.set(PENDING_FAILURE, encodeScoped(current, scope));
        }
      }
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

/** Canonical payload signed by `Helyx.MobileBundle` (`version|runtimeVersion|platform|sha256`). */
export function manifestSigningMessage(manifest: Manifest): string {
  return `${manifest.version}|${manifest.runtimeVersion ?? ""}|${manifest.platform ?? ""}|${manifest.sha256 ?? ""}`;
}

/**
 * Loads product modules only after `OtaController.boot()` has persisted the
 * launch counter and decided safe mode. On launch 3 (`boot.safeMode === true`),
 * `load` is never invoked at all so even a module that triggers a fatal Metro
 * error during evaluation cannot block the bare recovery shell. On launches
 * 1–2, any synchronous throw from `load` or `boot` also falls back to safe mode.
 */
export function loadProductsSafely<P>(
  boot: BootState,
  load: () => { products: P[]; boot?: () => void },
): { boot: BootState; products: P[] } {
  if (boot.safeMode) return { boot, products: [] };
  try {
    const loaded = load();
    if (!loaded || !Array.isArray(loaded.products)) {
      return { boot: { ...boot, safeMode: true }, products: [] };
    }
    loaded.boot?.();
    return { boot, products: loaded.products };
  } catch {
    return { boot: { ...boot, safeMode: true }, products: [] };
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
