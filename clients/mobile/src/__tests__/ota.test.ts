import { describe, expect, it, vi } from "vitest";
import { HEALTHY_MS, OtaController, checkManifest, matchesAsset, compareVersions, healthUrlOf, manifestUrlOf, parseManifest, pinnedKeyFor, type KeyValue, type UpdatesRuntime } from "../lib/ota";

function memory(): KeyValue & { data: Map<string, string> } {
  const data = new Map<string, string>();
  return { data, get: async (k) => data.get(k) ?? null, set: async (k, v) => void data.set(k, v) };
}

function runtime(current: string | null = "1.0.0"): UpdatesRuntime & { calls: string[] } {
  const calls: string[] = [];
  return {
    calls,
    currentVersion: () => current,
    runtimeVersion: () => "0.1.0",
    fetchUpdate: async () => (calls.push("fetch"), true),
    reload: async () => void calls.push("reload"),
    prepareRollback: async () => (calls.push("prepareRollback"), true),
  };
}

function controller(storage = memory(), updates = runtime(), fetchJson: (url: string) => Promise<unknown> = async () => ({ version: "1.1.0", runtimeVersion: "0.1.0" })) {
  const timers: { fn: () => void; ms: number }[] = [];
  const ota = new OtaController({
    storage,
    updates,
    manifestUrl: () => "https://studio:7878/ota/manifest",
    fetchJson,
    setTimer: (fn, ms) => (timers.push({ fn, ms }), timers.length),
    clearTimer: () => {},
  });
  return { ota, timers, storage, updates };
}

describe("safe mode", () => {
  it("starts in safe mode after two launches in a row that crashed", async () => {
    const storage = memory();
    expect((await controller(storage).ota.boot()).safeMode).toBe(false);
    expect((await controller(storage).ota.boot()).safeMode).toBe(false);
    const third = await controller(storage).ota.boot();
    expect(third).toEqual({ safeMode: true, failedLaunches: 2 });
  });

  it("clears the count after 30 healthy seconds", async () => {
    const storage = memory();
    await controller(storage).ota.boot();
    await controller(storage).ota.boot();
    const { ota, timers } = controller(storage);
    await ota.boot();
    const healthy = vi.fn();
    ota.startHeartbeat(healthy);
    expect(timers[0].ms).toBe(HEALTHY_MS);
    timers[0].fn();
    await vi.waitFor(() => expect(healthy).toHaveBeenCalled());
    expect((await controller(storage).ota.boot()).safeMode).toBe(false);
  });

  it("rolls back with a clean count in one tap", async () => {
    const { ota, storage, updates } = controller();
    await ota.boot();
    await ota.rollBack();
    expect(storage.data.get("helyx.ota.failedLaunches")).toBe("0");
    expect(updates.calls).toEqual(["prepareRollback", "reload"]);
  });

  it("keeps safe mode when Expo cannot prepare the embedded bundle", async () => {
    const { ota, storage, updates } = controller();
    await ota.boot();
    await ota.boot();
    updates.prepareRollback = async () => false;
    expect(await ota.rollBack()).toBe(false);
    expect((await controller(storage).ota.boot()).safeMode).toBe(true);
    expect(updates.calls).toEqual([]);
  });
});

describe("the manifest", () => {
  it("compares dotted versions as numbers", () => {
    expect(compareVersions("1.10.0", "1.9.9")).toBe(1);
    expect(compareVersions("1.0", "1.0.0")).toBe(0);
    expect(compareVersions("0.9.1", "1.0.0")).toBe(-1);
  });

  it("offers a newer bundle of the same runtime", () => {
    const m = parseManifest({ version: "1.1.0", runtimeVersion: "0.1.0" })!;
    expect(checkManifest(m, "1.0.0", "0.1.0").state).toBe("available");
    expect(checkManifest(m, "1.1.0", "0.1.0").state).toBe("current");
    expect(checkManifest(m, null, "0.1.0").state).toBe("available");
    expect(checkManifest(m, "1.0.0", "0.2.0").state).toBe("incompatible");
  });

  it("refuses a manifest with no version", () => {
    expect(parseManifest({ runtimeVersion: "1" })).toBeNull();
    expect(parseManifest("1.0.0")).toBeNull();
  });

  it("checks the server and applies the update", async () => {
    const signed = { version: "1.1.0", runtimeVersion: "0.1.0", signature: "sig", publicKey: "key", sha256: "00".repeat(32) };
    const { ota, updates } = controller(memory(), runtime(), async () => signed);
    const check = await ota.checkForUpdate();
    expect(check.state).toBe("available");
    expect(await ota.applyUpdate()).toBe(true);
    expect(updates.calls).toEqual(["fetch", "reload"]);
  });

  it("refuses unsigned updates and checks the Expo asset against the signed digest", async () => {
    const { ota, updates } = controller();
    expect(await ota.applyUpdate()).toBe(false);
    expect(updates.calls).toEqual([]);
    const signed = { version: "1.1.0", runtimeVersion: "0.1.0", notes: null, sha256: "00".repeat(32) };
    const asset = { runtimeVersion: "0.1.0", extra: { helyxVersion: "1.1.0" }, launchAsset: { hash: "A".repeat(43) } };
    expect(matchesAsset(asset, signed)).toBe(true);
    expect(matchesAsset(asset, { ...signed, sha256: "ff".repeat(32) })).toBe(false);
  });

  it("reports a failed fetch as an error", async () => {
    const { ota } = controller(memory(), runtime(), async () => {
      throw new Error("offline");
    });
    expect(await ota.checkForUpdate()).toEqual({ state: "error", reason: "offline" });
  });
});

describe("signed manifests and health reports", () => {
  it("keeps the signature fields of a Helyx manifest", () => {
    const m = parseManifest({
      version: "0.1.2",
      runtimeVersion: "0.1.0",
      notes: "Fix swipe gesture",
      sha256: "ab",
      signature: "sig",
      publicKey: "key",
      url: "/mobile/bundles/0.1.2",
      publishedAt: 1,
    });
    expect(m).toEqual({
      version: "0.1.2",
      runtimeVersion: "0.1.0",
      notes: "Fix swipe gesture",
      sha256: "ab",
      signature: "sig",
      publicKey: "key",
      url: "/mobile/bundles/0.1.2",
    });
    expect(parseManifest({ version: "1.0.0", sha256: 1 })).toEqual({ version: "1.0.0", runtimeVersion: null, notes: null });
  });

  function reporting(storage = memory()) {
    const posts: { url: string; body: unknown }[] = [];
    const ota = new OtaController({
      storage,
      updates: runtime(),
      manifestUrl: () => manifestUrlOf("studio", 7878),
      fetchJson: async () => ({}),
      healthUrl: () => healthUrlOf("studio", 7878),
      postJson: async (url, body) => void posts.push({ url, body }),
      setTimer: () => 0,
      clearTimer: () => {},
    });
    return { ota, posts };
  }

  it("reports a healthy bundle", async () => {
    const { ota, posts } = reporting();
    await ota.markHealthy();
    await vi.waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toEqual({ url: "https://studio:7878/mobile/health", body: { version: "1.0.0", status: "healthy" } });
  });

  it("reports a failed bundle when safe mode starts", async () => {
    const storage = memory();
    await reporting(storage).ota.boot();
    await reporting(storage).ota.boot();
    const { ota, posts } = reporting(storage);
    expect((await ota.boot()).safeMode).toBe(true);
    await vi.waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0].body).toEqual({ version: "1.0.0", status: "failed", reason: "2 launches did not get healthy" });
  });

  it("does not report a roll back as healthy, and never throws", async () => {
    const { ota, posts } = reporting();
    await ota.rollBack();
    expect(posts).toEqual([]);
    const offline = new OtaController({
      storage: memory(),
      updates: runtime(),
      manifestUrl: () => null,
      fetchJson: async () => ({}),
      healthUrl: () => "https://studio:7878/mobile/health",
      postJson: async () => {
        throw new Error("offline");
      },
      setTimer: () => 0,
      clearTimer: () => {},
    });
    expect(await offline.reportHealth("healthy")).toBe(false);
    expect(await controller().ota.reportHealth("healthy")).toBe(false);
  });

  it("serves the manifest and the health report under /mobile", () => {
    expect(manifestUrlOf("::1", 7878)).toBe("https://[::1]:7878/mobile/manifest.json");
  });

  it("clears launch count on clean background and skips failed reports for embedded launches", async () => {
    const storage = memory();
    const first = controller(storage);
    await first.ota.boot();
    await first.ota.markCleanBackground();
    const second = controller(storage);
    await second.ota.boot();
    await second.ota.markCleanBackground();
    expect((await controller(storage).ota.boot()).safeMode).toBe(false);

    const posts: unknown[] = [];
    const embeddedStorage = memory();
    const embeddedRuntime: UpdatesRuntime = { ...runtime("0.1.0"), isEmbedded: () => true };
    const makeEmbedded = () =>
      new OtaController({
        storage: embeddedStorage,
        updates: embeddedRuntime,
        manifestUrl: () => manifestUrlOf("studio", 7878),
        fetchJson: async () => ({}),
        healthUrl: () => healthUrlOf("studio", 7878),
        postJson: async (_url, body) => void posts.push(body),
        setTimer: () => 0,
        clearTimer: () => {},
      });
    await makeEmbedded().boot();
    await makeEmbedded().boot();
    expect((await makeEmbedded().boot()).safeMode).toBe(true);
    expect(posts).toEqual([]);
  });

  it("pins the server signing key on first manifest and rejects a different key", async () => {
    const storage = memory();
    const first = controller(storage, runtime(), async () => ({
      version: "1.1.0",
      runtimeVersion: "0.1.0",
      publicKey: "key-A",
      signature: "sig-A",
      sha256: "00".repeat(32),
    }));
    expect((await first.ota.checkForUpdate()).state).toBe("available");

    const rotated = controller(storage, runtime(), async () => ({
      version: "1.2.0",
      runtimeVersion: "0.1.0",
      publicKey: "key-B",
      signature: "sig-B",
      sha256: "11".repeat(32),
    }));
    expect(await rotated.ota.checkForUpdate()).toEqual({
      state: "error",
      reason: "The server's signing key does not match the pinned key.",
    });

    await rotated.ota.clearPinnedKey();
    expect((await rotated.ota.checkForUpdate()).state).toBe("available");
  });

  it("scopes signing key pins by serverKey and disables update checks when OTA is off", async () => {
    const storage = memory();
    let activeServer = "paired:server-a";
    let key = "key-A";
    const ota = new OtaController({
      storage,
      updates: runtime(),
      serverKey: () => activeServer,
      manifestUrl: () => manifestUrlOf("studio", 7878),
      fetchJson: async () => ({
        version: "1.1.0",
        runtimeVersion: "0.1.0",
        publicKey: key,
        signature: "sig",
        sha256: "00".repeat(32),
      }),
      setTimer: () => 0,
      clearTimer: () => {},
    });
    expect((await ota.checkForUpdate()).state).toBe("available");
    activeServer = "paired:server-b";
    key = "key-B";
    expect((await ota.checkForUpdate()).state).toBe("available");
    activeServer = "paired:server-a";
    expect((await ota.checkForUpdate()).state).toBe("error");

    const disabled = new OtaController({
      storage: memory(),
      updates: { ...runtime(), isEnabled: () => false },
      manifestUrl: () => manifestUrlOf("studio", 7878),
      fetchJson: async () => ({ version: "1.1.0", runtimeVersion: "0.1.0" }),
      setTimer: () => 0,
      clearTimer: () => {},
    });
    expect(disabled.enabled).toBe(false);
    expect(await disabled.checkForUpdate()).toEqual({
      state: "error",
      reason: "Over-the-wire updates are not enabled in this build.",
    });
  });

  it("encodes scoped signing keys with only SecureStore-valid characters without collisions", () => {
    const keys = [
      pinnedKeyFor(null),
      pinnedKeyFor("paired:studio"),
      pinnedKeyFor("local:[::1]:4443"),
      pinnedKeyFor("paired:a_b"),
      pinnedKeyFor("paired:a_5f_b"),
      pinnedKeyFor("paired:my server/prod"),
    ];
    for (const key of keys) {
      expect(key).toMatch(/^[\w.-]+$/);
    }
    expect(new Set(keys).size).toBe(keys.length);
  });
});
