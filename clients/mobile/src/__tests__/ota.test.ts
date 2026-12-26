import { describe, expect, it, vi } from "vitest";
import {
  HEALTHY_MS, OtaController, checkManifest, clearOtaServerState, compareVersions, loadProductsSafely, manifestUrlOf, matchesAsset, parseManifest, pinnedKeyFor,
  type KeyValue, type OtaDeps, type UpdatesRuntime,
} from "../lib/ota";

const ZERO_SHA = "00".repeat(32);

type MemoryStore = KeyValue & { data: Map<string, string> };
type MockRuntime = UpdatesRuntime & { calls: string[] };
type ControllerOverrides = Omit<Partial<OtaDeps>, "storage" | "updates"> & { storage?: MemoryStore; updates?: MockRuntime };

function memory(): MemoryStore {
  const data = new Map<string, string>();
  return { data, get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
}

function runtime(current: string | null = "1.0.0", over: Partial<UpdatesRuntime> = {}): MockRuntime {
  const calls: string[] = [];
  return {
    calls,
    currentVersion: () => current,
    runtimeVersion: () => "0.1.0",
    fetchUpdate: async () => (calls.push("fetch"), true),
    reload: async () => void calls.push("reload"),
    prepareRollback: async () => (calls.push("prepareRollback"), true),
    ...over,
  };
}

const signedManifest = (over: Record<string, unknown> = {}) => ({
  version: "1.1.0",
  runtimeVersion: "0.1.0",
  signature: "sig",
  publicKey: "key",
  sha256: ZERO_SHA,
  ...over,
});

function controller(over: ControllerOverrides = {}) {
  const storage = over.storage ?? memory();
  const updates = over.updates ?? runtime();
  const timers: { fn: () => void; ms: number }[] = [];
  const ota = new OtaController({
    manifestUrl: () => "https://studio:7878/ota/manifest",
    fetchJson: async () => ({ version: "1.1.0", runtimeVersion: "0.1.0" }),
    setTimer: (fn, ms) => (timers.push({ fn, ms }), timers.length),
    clearTimer: () => {},
    ...over,
    storage,
    updates,
  });
  return { ota, timers, storage, updates };
}

function reporting(over: ControllerOverrides = {}) {
  const reports: unknown[] = [];
  const ctx = controller({
    manifestUrl: () => manifestUrlOf("studio", 7878),
    fetchJson: async () => ({}),
    canReportHealth: () => true,
    sendHealth: async (body) => void reports.push(body),
    ...over,
  });
  return { ...ctx, reports };
}

describe("safe mode", () => {
  it("trips safe mode after two failed launches and clears on heartbeat or clean background", async () => {
    const cleanStorage = memory();
    for (let i = 0; i < 2; i++) {
      const { ota } = controller({ storage: cleanStorage });
      await ota.boot();
      await ota.markCleanBackground();
    }
    expect((await controller({ storage: cleanStorage }).ota.boot()).safeMode).toBe(false);

    const storage = memory();
    expect((await controller({ storage }).ota.boot()).safeMode).toBe(false);
    expect((await controller({ storage }).ota.boot()).safeMode).toBe(false);
    const { ota, timers } = controller({ storage });
    expect(await ota.boot()).toEqual({ safeMode: true, failedLaunches: 2, failedVersion: null });

    const healthy = vi.fn();
    ota.startHeartbeat(healthy);
    expect(timers[0].ms).toBe(HEALTHY_MS);
    timers[0].fn();
    await vi.waitFor(() => expect(healthy).toHaveBeenCalled());
    expect((await controller({ storage }).ota.boot()).safeMode).toBe(false);
  });

  it("rolls back with a clean count, or keeps safe mode when rollback preparation fails", async () => {
    const ok = controller();
    await ok.ota.boot();
    await ok.ota.rollBack();
    expect(ok.storage.data.get("helyx.ota.failedLaunches")).toBe("0");
    expect(ok.updates.calls).toEqual(["prepareRollback", "reload"]);

    const fail = controller({ updates: runtime("1.0.0", { prepareRollback: async () => false }) });
    await fail.ota.boot();
    await fail.ota.boot();
    expect(await fail.ota.rollBack()).toBe(false);
    expect((await controller({ storage: fail.storage }).ota.boot()).safeMode).toBe(true);
    expect(fail.updates.calls).toEqual([]);
  });
});

describe("the manifest", () => {
  it("compares versions, checks compatibility, parses manifests, and formats URLs", () => {
    for (const [a, b, expected] of [
      ["1.10.0", "1.9.9", 1],
      ["1.0", "1.0.0", 0],
      ["0.9.1", "1.0.0", -1],
      ["0.3.2-rc.1", "0.3.2", -1],
      ["0.3.2", "0.3.2-rc.1", 1],
      ["0.3.2-rc.2", "0.3.2-rc.10", -1],
      ["0.3.2-alpha.1", "0.3.2-beta", -1],
      ["0.3.2+build.1", "0.3.2+build.2", 0],
      ["1.2.3-rc.20261226131500999", "1.2.3-rc.20261226131501000", -1],
      ["1.2.3-rc.20261226131501000", "1.2.3-rc.20261226131500999", 1],
      ["1.2.20261226131500999", "1.2.20261226131501000", -1],
    ] as const) {
      expect(compareVersions(a, b), `compareVersions(${a}, ${b})`).toBe(expected);
    }

    const m = parseManifest({ version: "1.1.0", runtimeVersion: "0.1.0" })!;
    for (const [current, rt, state] of [
      ["1.0.0", "0.1.0", "available"],
      ["1.1.0", "0.1.0", "current"],
      [null, "0.1.0", "available"],
      ["1.0.0", "0.2.0", "incompatible"],
    ] as const) {
      expect(checkManifest(m, current, rt).state, `checkManifest(${current}, ${rt})`).toBe(state);
    }

    expect(parseManifest({ runtimeVersion: "1" })).toBeNull();
    expect(parseManifest({ version: "not-semver" })).toBeNull();
    expect(parseManifest("1.0.0")).toBeNull();
    expect(parseManifest({ version: "1.0.0", sha256: 1 })).toEqual({ version: "1.0.0", runtimeVersion: null, notes: null });
    const expected = {
      version: "0.1.2",
      runtimeVersion: "0.1.0",
      notes: "Fix swipe gesture",
      sha256: "ab",
      signature: "sig",
      publicKey: "key",
      url: "/mobile/bundles/0.1.2",
    };
    expect(parseManifest({ ...expected, publishedAt: 1 })).toEqual(expected);
    expect(manifestUrlOf("::1", 7878)).toBe("https://[::1]:7878/mobile/manifest.json");
  });

  it("applies signed updates, rejects unsigned or mismatched assets, and reports fetch errors", async () => {
    const ok = controller({ fetchJson: async () => signedManifest() });
    expect((await ok.ota.checkForUpdate()).state).toBe("available");
    expect(await ok.ota.applyUpdate()).toBe(true);
    expect(ok.updates.calls).toEqual(["fetch", "reload"]);

    const unsigned = controller();
    expect(await unsigned.ota.applyUpdate()).toBe(false);
    expect(unsigned.updates.calls).toEqual([]);

    const signed = { version: "1.1.0", runtimeVersion: "0.1.0", notes: null, sha256: ZERO_SHA };
    const asset = { runtimeVersion: "0.1.0", extra: { helyxVersion: "1.1.0" }, launchAsset: { hash: "A".repeat(43) } };
    expect(matchesAsset(asset, signed)).toBe(true);
    expect(matchesAsset(asset, { ...signed, sha256: "ff".repeat(32) })).toBe(false);

    const offline = controller({ fetchJson: () => Promise.reject(new Error("offline")) });
    expect(await offline.ota.checkForUpdate()).toEqual({ state: "error", reason: "offline" });
  });
});

describe("health reports", () => {
  it("reports healthy and failed OTA bundles, and suppresses reports on rollback, errors, or embedded launches", async () => {
    const healthy = reporting();
    await healthy.ota.markHealthy();
    await vi.waitFor(() => expect(healthy.reports).toHaveLength(1));
    expect(healthy.reports[0]).toEqual({ version: "1.0.0", status: "healthy" });

    const failedStorage = memory();
    for (let i = 0; i < 2; i++) await reporting({ storage: failedStorage }).ota.boot();
    const failed = reporting({ storage: failedStorage });
    expect((await failed.ota.boot()).safeMode).toBe(true);
    await vi.waitFor(() => expect(failed.reports).toHaveLength(1));
    expect(failed.reports[0]).toEqual({ version: "1.0.0", status: "failed", reason: "2 launches did not get healthy" });

    const embeddedStorage = memory();
    const embeddedUpdates = runtime("0.1.0", { isEmbedded: () => true });
    const embeddedReports: unknown[] = [];
    const sendEmbedded = async (body: unknown) => {
      embeddedReports.push(body);
    };
    for (let i = 0; i < 2; i++) {
      await reporting({ storage: embeddedStorage, updates: embeddedUpdates, sendHealth: sendEmbedded }).ota.boot();
    }
    const embedded = reporting({ storage: embeddedStorage, updates: embeddedUpdates, sendHealth: sendEmbedded });
    expect((await embedded.ota.boot()).safeMode).toBe(true);
    expect(await embedded.ota.reportHealth("healthy")).toBe(false);
    expect(await embedded.ota.reportHealth("failed")).toBe(false);
    expect(embeddedReports).toEqual([]);

    const disabled = reporting({ updates: runtime("1.0.0", { isEnabled: () => false }) });
    expect(await disabled.ota.reportHealth("healthy")).toBe(false);
    expect(await disabled.ota.reportHealth("failed")).toBe(false);
    expect(disabled.reports).toEqual([]);

    const rolled = reporting();
    await rolled.ota.rollBack();
    expect(rolled.reports).toEqual([]);

    const offline = reporting({ manifestUrl: () => null, sendHealth: () => Promise.reject(new Error("offline")) });
    expect(await offline.ota.reportHealth("healthy")).toBe(false);
    expect(await controller().ota.reportHealth("healthy")).toBe(false);
  });
});

describe("signing key pinning and build gate", () => {
  it("pins signing keys per server scope, rejects rotation until cleared, and encodes keys safely", async () => {
    const storage = memory();
    const first = controller({ storage, fetchJson: async () => signedManifest({ publicKey: "key-A", signature: "sig-A" }) });
    expect((await first.ota.checkForUpdate()).state).toBe("available");

    const rotated = controller({
      storage,
      fetchJson: async () => signedManifest({ version: "1.2.0", publicKey: "key-B", signature: "sig-B", sha256: "11".repeat(32) }),
    });
    expect(await rotated.ota.checkForUpdate()).toEqual({
      state: "error",
      reason: "The server's signing key does not match the pinned key.",
    });

    await rotated.ota.clearPinnedKey();
    expect((await rotated.ota.checkForUpdate()).state).toBe("available");

    let activeServer = "paired:server-a";
    let key = "key-A";
    const scoped = controller({
      serverKey: () => activeServer,
      manifestUrl: () => manifestUrlOf("studio", 7878),
      fetchJson: async () => signedManifest({ publicKey: key }),
    });
    expect((await scoped.ota.checkForUpdate()).state).toBe("available");
    activeServer = "paired:server-b";
    key = "key-B";
    expect((await scoped.ota.checkForUpdate()).state).toBe("available");
    activeServer = "paired:server-a";
    expect((await scoped.ota.checkForUpdate()).state).toBe("error");

    const keys = [
      pinnedKeyFor(null),
      pinnedKeyFor("paired:studio"),
      pinnedKeyFor("local:[::1]:4443"),
      pinnedKeyFor("paired:a_b"),
      pinnedKeyFor("paired:a_5f_b"),
      pinnedKeyFor("paired:my server/prod"),
    ];
    for (const encoded of keys) {
      expect(encoded, `encoded key ${encoded}`).toMatch(/^[\w.-]+$/);
    }
    expect(new Set(keys).size).toBe(keys.length);
  });

  it("disables update checks when OTA is off", async () => {
    const disabled = controller({
      updates: runtime("1.0.0", { isEnabled: () => false }),
      manifestUrl: () => manifestUrlOf("studio", 7878),
    });
    expect(disabled.ota.enabled).toBe(false);
    expect(await disabled.ota.checkForUpdate()).toEqual({
      state: "error",
      reason: "Over-the-wire updates are not enabled in this build.",
    });
  });

  it("scopes attempted, pending, and running bundle reports to their source server", async () => {
    const storage = memory();
    let activeScope = "paired:server-a";
    let runningVersion = "1.0.0";
    const health: { scope: string; body: unknown }[] = [];
    const { ota } = controller({
      storage,
      serverKey: () => activeScope,
      updates: runtime("1.0.0", { currentVersion: () => runningVersion }),
      manifestUrl: () => manifestUrlOf("studio", 7878),
      fetchJson: async () => signedManifest({ version: "1.1.0" }),
      canReportHealth: () => true,
      sendHealth: async (b) => void health.push({ scope: activeScope, body: b }),
    });

    // Boot 1 increments launch count to 1; intentional applyUpdate resets it to 0 before reload.
    expect((await ota.boot(true)).safeMode).toBe(false);
    expect(storage.data.get("helyx.ota.failedLaunches")).toBe("1");
    expect(await ota.applyUpdate()).toBe(true);
    expect(storage.data.get("helyx.ota.failedLaunches")).toBe("0");

    // Simulate early crash on 1.1.0 falling back to 1.0.0. Switching to server B must NOT leak server A's failure.
    const nextBoot = await ota.boot(true);
    expect(nextBoot.safeMode).toBe(false);
    expect(nextBoot.failedVersion).toBe("1.1.0");
    activeScope = "paired:server-b";
    expect(await ota.reportPendingFailure()).toBe(false);
    expect(health).toEqual([]);

    // Reconnecting to server A delivers the failure and clears the queue.
    activeScope = "paired:server-a";
    expect(await ota.reportPendingFailure()).toBe(true);
    expect(health).toEqual([{ scope: "paired:server-a", body: { version: "1.1.0", status: "failed", reason: "Launch failed or rolled back" } }]);
    expect(await ota.reportPendingFailure()).toBe(false);

    // Installing 1.1.0 from server A attributes running health strictly to server A.
    expect(await ota.applyUpdate()).toBe(true);
    runningVersion = "1.1.0";
    await ota.boot(true);
    activeScope = "paired:server-b";
    expect(await ota.reportHealth("healthy")).toBe(false);
    expect(await ota.reportHealth("failed")).toBe(false);
    activeScope = "paired:server-a";
    expect(await ota.reportHealth("healthy")).toBe(true);
    expect(health).toHaveLength(2);
    expect(health[1]).toEqual({ scope: "paired:server-a", body: { version: "1.1.0", status: "healthy" } });

    // A terminal unknown-bundle error drops a stale pending failure instead of retrying forever.
    await ota.rollBack();
    const pruned = controller({
      storage,
      serverKey: () => "paired:server-a",
      updates: runtime("1.0.0"),
      canReportHealth: () => true,
      sendHealth: () => Promise.reject(new Error("unknown bundle")),
    });
    expect(await pruned.ota.reportPendingFailure()).toBe(true);
    expect(await pruned.ota.reportPendingFailure()).toBe(false);

    // Replacing the server mid-download (different name OR same-name re-pair via serverGen)
    // aborts applyUpdate, rolls back the staged download, and never writes ATTEMPTED.
    for (const mode of ["switch-name", "same-name-repair"] as const) {
      activeScope = "paired:server-a";
      runningVersion = "1.0.0";
      const midStorage = memory();
      let resolveFetch!: (ok: boolean) => void;
      const midUpdates = runtime("1.0.0", {
        fetchUpdate: () => new Promise<boolean>((r) => { resolveFetch = r; }),
      });
      const mid = controller({
        storage: midStorage,
        serverKey: () => activeScope,
        updates: midUpdates,
        manifestUrl: () => manifestUrlOf("studio", 7878),
        fetchJson: async () => signedManifest({ version: "1.2.0" }),
      });
      const applying = mid.ota.applyUpdate();
      await vi.waitFor(() => expect(resolveFetch).toBeDefined());
      if (mode === "switch-name") activeScope = "paired:server-b";
      else await clearOtaServerState(midStorage);
      resolveFetch(true);
      expect(await applying, mode).toBe(false);
      expect(midUpdates.calls, mode).toEqual(["prepareRollback"]);
      expect(midStorage.data.get("helyx.ota.attemptedVersion") ?? "", mode).toBe("");
    }
  });

  it("skips product loading on safe-mode boot and catches synchronous load errors", () => {
    const throwing = loadProductsSafely({ safeMode: false, failedLaunches: 0 }, () => {
      throw new Error("broken product module");
    });
    expect(throwing.boot.safeMode).toBe(true);
    expect(throwing.products).toEqual([]);

    let called = false;
    const skipped = loadProductsSafely({ safeMode: true, failedLaunches: 2 }, () => {
      called = true;
      return { products: ["p"] };
    });
    expect(called).toBe(false);
    expect(skipped.boot.safeMode).toBe(true);
    expect(skipped.products).toEqual([]);
  });
});
