import { describe, expect, it, vi } from "vitest";
import { HEALTHY_MS, OtaController, checkManifest, compareVersions, parseManifest, type KeyValue, type UpdatesRuntime } from "../lib/ota";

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
    rollBack: async () => void calls.push("rollBack"),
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
    expect(updates.calls).toEqual(["rollBack"]);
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
    const { ota, updates } = controller();
    const check = await ota.checkForUpdate();
    expect(check.state).toBe("available");
    expect(await ota.applyUpdate()).toBe(true);
    expect(updates.calls).toEqual(["fetch", "reload"]);
  });

  it("reports a failed fetch as an error", async () => {
    const { ota } = controller(memory(), runtime(), async () => {
      throw new Error("offline");
    });
    expect(await ota.checkForUpdate()).toEqual({ state: "error", reason: "offline" });
  });
});
