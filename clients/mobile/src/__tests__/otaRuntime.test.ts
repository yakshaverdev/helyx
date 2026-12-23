import { beforeEach, describe, expect, it, vi } from "vitest";
import type { Store } from "../lib/store";

const { defaultState, state, setExtraParamAsync, checkForUpdateAsync, fetchUpdateAsync, reloadAsync } = vi.hoisted(() => {
  const defaultState = () => ({
    isEnabled: true,
    isEmbeddedLaunch: false,
    runtimeVersion: "0.1.0",
    manifest: { extra: { helyxVersion: "1.0.0" } } as Record<string, unknown>,
    expoConfig: null as Record<string, unknown> | null,
    hasCert: true,
  });
  return {
    defaultState,
    state: defaultState(),
    setExtraParamAsync: vi.fn(async () => {}),
    checkForUpdateAsync: vi.fn(),
    fetchUpdateAsync: vi.fn(),
    reloadAsync: vi.fn(async () => {}),
  };
});

vi.mock("react-native", () => ({ Platform: { OS: "ios" } }));
vi.mock("expo-constants", () => ({ default: { get expoConfig() { return state.expoConfig; } } }));
vi.mock("expo-updates", () => ({
  get isEnabled() { return state.isEnabled; },
  get isEmbeddedLaunch() { return state.isEmbeddedLaunch; },
  get runtimeVersion() { return state.runtimeVersion; },
  get manifest() { return state.manifest; },
  setExtraParamAsync,
  checkForUpdateAsync,
  fetchUpdateAsync,
  reloadAsync,
}));
vi.mock("expo-secure-store", () => {
  const data = new Map<string, string>();
  return {
    getItemAsync: vi.fn(async (k: string) => data.get(k) ?? null),
    setItemAsync: vi.fn(async (k: string, v: string) => void data.set(k, v)),
    deleteItemAsync: vi.fn(async (k: string) => void data.delete(k)),
  };
});
vi.mock("../../modules/helyx-ffi/src", () => ({ hasOtaCodeSigning: () => state.hasCert }));

import { createOta } from "../lib/otaRuntime";

const SHA = "ab".repeat(32);
const HASH_B64URL = Buffer.from(SHA, "hex").toString("base64url");
const SIGNED_MANIFEST = {
  version: "1.1.0",
  runtimeVersion: "0.1.0",
  platform: "ios",
  sha256: SHA,
  signature: "sig-ok",
  publicKey: "pub-key-1",
};

const expoManifest = (hash = HASH_B64URL, url = "https://example.com/bundle.js") => ({
  runtimeVersion: "0.1.0",
  extra: { helyxVersion: "1.1.0" },
  launchAsset: { hash, url },
});

function fakeStore(manifestReply: unknown): Store {
  return {
    getState: () => ({ server: { kind: "paired", name: "studio", routes: [{ host: "10.0.0.1", port: 7878 }], pairedAt: 1 } }),
    mobileRequest: vi.fn(async () => manifestReply),
  } as unknown as Store;
}

beforeEach(() => {
  Object.assign(state, defaultState());
  vi.clearAllMocks();
});

describe("otaRuntime native code signing gate", () => {
  it("stays enabled after a downloaded OTA launch when Constants.expoConfig is null and a native certificate is embedded", async () => {
    const manifest = expoManifest();
    checkForUpdateAsync.mockResolvedValueOnce({ isAvailable: true, manifest });
    fetchUpdateAsync.mockResolvedValueOnce({ isNew: true, manifest });

    const ota = createOta(fakeStore(SIGNED_MANIFEST));
    expect(ota.enabled).toBe(true);
    expect((await ota.checkForUpdate()).state).toBe("available");
    expect(await ota.applyUpdate()).toBe(true);
    expect(fetchUpdateAsync).toHaveBeenCalledTimes(1);
    expect(reloadAsync).toHaveBeenCalledTimes(1);
  });

  it("disables OTA and refuses to fetch when the native binary has no embedded signing certificate", async () => {
    state.expoConfig = { version: "0.1.0" };
    state.hasCert = false;

    const ota = createOta(fakeStore(SIGNED_MANIFEST));
    expect(ota.enabled).toBe(false);
    expect(await ota.checkForUpdate()).toEqual({
      state: "error",
      reason: "Over-the-wire updates are not enabled in this build.",
    });
    expect(await ota.applyUpdate()).toBe(false);
    expect(checkForUpdateAsync).not.toHaveBeenCalled();
    expect(fetchUpdateAsync).not.toHaveBeenCalled();
  });

  it("forces a rollback directive on hash mismatch even from an embedded launch and throws if rollback fails", async () => {
    state.isEmbeddedLaunch = true;
    checkForUpdateAsync.mockResolvedValueOnce({ isAvailable: true, manifest: expoManifest() });
    fetchUpdateAsync
      .mockResolvedValueOnce({ isNew: true, manifest: expoManifest("wrong-hash", "https://example.com/evil.js") })
      .mockResolvedValueOnce({ isRollBackToEmbedded: false });

    const ota = createOta(fakeStore(SIGNED_MANIFEST));
    await expect(ota.applyUpdate()).rejects.toThrow("could not be rolled back");
    expect(setExtraParamAsync).toHaveBeenCalledWith("helyx-rollback", "1");
    expect(reloadAsync).not.toHaveBeenCalled();
  });
});
