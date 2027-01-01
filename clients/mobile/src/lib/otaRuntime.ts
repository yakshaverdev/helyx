// The OTA controller of a device build: expo-updates for the bundles, the
// secure store for the launch count, and the manifest of the paired server.

import { Platform } from "react-native";
import Constants from "expo-constants";
import * as Updates from "expo-updates";
import { createContext, useContext } from "react";
import { hasOtaCodeSigning, verifyEd25519 } from "../../modules/helyx-ffi/src";
import { matchesAsset, manifestUrlOf, OtaController, type BootState, type UpdatesRuntime } from "./ota";
import { secureStorage } from "./secureStorage";
import { serverKeyOf, type Store } from "./store";

async function requestRollback(): Promise<boolean> {
  if (!Updates.isEnabled) return false;
  // The server answers this flag with a roll back to the embedded bundle.
  await Updates.setExtraParamAsync("helyx-rollback", "1");
  try {
    const result = await Updates.fetchUpdateAsync();
    return result.isRollBackToEmbedded;
  } finally {
    await Updates.setExtraParamAsync("helyx-rollback", null);
  }
}

// expo-updates persists downloaded bundles before JS sees the result. Only allow
// OTA downloads when the native binary itself embeds an Expo code-signing cert
// (Expo.plist on iOS / AndroidManifest.xml on Android) so FileDownloader verifies
// the manifest signature and asset hash before markUpdateFinished() across both
// embedded and subsequent downloaded launches.
const hasNativeCodeSigning = () => hasOtaCodeSigning();

const runtime: UpdatesRuntime = {
  currentVersion: () => (Updates.manifest as { extra?: { helyxVersion?: string } }).extra?.helyxVersion ?? Constants.expoConfig?.version ?? null,
  runtimeVersion: () => Updates.runtimeVersion,
  isEnabled: () => Updates.isEnabled && hasNativeCodeSigning(),
  isEmbedded: () => Updates.isEmbeddedLaunch,
  fetchUpdate: async (signed) => {
    if (!Updates.isEnabled || !hasNativeCodeSigning() || (signed.platform !== "all" && signed.platform !== Platform.OS)) return false;
    // Clear any stale rollback flag left behind by an interrupted rollback.
    await Updates.setExtraParamAsync("helyx-rollback", null);
    await Updates.setExtraParamAsync("helyx-hash", signed.sha256);
    let downloaded: Awaited<ReturnType<typeof Updates.fetchUpdateAsync>>;
    try {
      const check = await Updates.checkForUpdateAsync();
      if (!check.isAvailable || !matchesAsset(check.manifest, signed)) return false;
      downloaded = await Updates.fetchUpdateAsync();
    } finally {
      await Updates.setExtraParamAsync("helyx-hash", null);
    }
    if (downloaded.isNew && matchesAsset(downloaded.manifest, signed)) return true;
    // An update written by fetchUpdateAsync that failed verification must not
    // remain pending for the next cold launch — force a rollBackToEmbedded
    // directive even if the currently running bundle is the embedded one.
    if (downloaded.isNew) {
      const rolledBack = await requestRollback();
      if (!rolledBack) {
        throw new Error("Downloaded update failed verification and could not be rolled back.");
      }
    }
    return false;
  },
  reload: () => Updates.reloadAsync(),
  prepareRollback: async (force = false) => {
    if (!Updates.isEnabled) return !force;
    if (!force && Updates.isEmbeddedLaunch) return true;
    return requestRollback();
  },
};

export function createOta(store: Store): OtaController {
  const server = () => store.getState().server;
  return new OtaController({
    storage: secureStorage,
    updates: runtime,
    serverKey: () => {
      const s = server();
      return s ? serverKeyOf(s) : null;
    },
    legacyServerKey: () => server()?.legacyOtaScope ?? null,
    manifestUrl: () => {
      const s = server();
      const route = s?.routes[0];
      return route ? manifestUrlOf(route.host, route.port) : null;
    },
    // Fetch signed manifests and send health reports over the authenticated
    // WebSocket (`mobile_ota` extension), verifying Ed25519 signatures in
    // native Rust (`ring`) before trusting or pinning any server key.
    fetchJson: () => store.mobileRequest(Platform.OS),
    verifySignature: verifyEd25519,
    canReportHealth: () => Boolean(server()?.routes[0]),
    sendHealth: (body) => store.mobileRequest(Platform.OS, body),
    setTimer: (fn, ms) => setTimeout(fn, ms),
    clearTimer: (t) => clearTimeout(t as ReturnType<typeof setTimeout>),
  });
}

export interface OtaState {
  controller: OtaController;
  boot: BootState;
}

const OtaContext = createContext<OtaState | null>(null);
export const OtaProvider = OtaContext.Provider;

export function useOta(): OtaState | null {
  return useContext(OtaContext);
}
