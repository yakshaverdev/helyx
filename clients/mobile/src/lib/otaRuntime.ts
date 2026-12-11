// The OTA controller of a device build: expo-updates for the bundles, the
// secure store for the launch count, and the manifest of the paired server.

import Constants from "expo-constants";
import * as Updates from "expo-updates";
import { createContext, useContext } from "react";
import { healthUrlOf, manifestUrlOf, OtaController, type BootState, type UpdatesRuntime } from "./ota";
import { secureStorage } from "./secureStorage";
import type { ServerConfig } from "./store";

const runtime: UpdatesRuntime = {
  currentVersion: () => Constants.expoConfig?.version ?? null,
  runtimeVersion: () => Updates.runtimeVersion,
  fetchUpdate: async () => {
    if (!Updates.isEnabled) return false;
    const check = await Updates.checkForUpdateAsync();
    if (!check.isAvailable && !check.isRollBackToEmbedded) return false;
    const result = await Updates.fetchUpdateAsync();
    return result.isNew || !!result.isRollBackToEmbedded;
  },
  reload: () => Updates.reloadAsync(),
  rollBack: async () => {
    if (!Updates.isEnabled) return;
    // The server answers this flag with a roll back to the embedded bundle.
    await Updates.setExtraParamAsync("helyx-rollback", "1");
    await Updates.fetchUpdateAsync().catch(() => null);
    await Updates.setExtraParamAsync("helyx-rollback", null);
    await Updates.reloadAsync();
  },
};

export function createOta(server: () => ServerConfig | null): OtaController {
  return new OtaController({
    storage: secureStorage,
    updates: runtime,
    manifestUrl: () => {
      const s = server();
      const route = s?.routes[0];
      return route ? manifestUrlOf(route.host, route.port) : null;
    },
    fetchJson: async (url) => {
      const response = await fetch(url, { headers: { accept: "application/json" } });
      if (!response.ok) throw new Error(`The server answered ${response.status}.`);
      return response.json();
    },
    healthUrl: () => {
      const route = server()?.routes[0];
      return route ? healthUrlOf(route.host, route.port) : null;
    },
    postJson: async (url, body) => {
      const response = await fetch(url, {
        method: "POST",
        headers: { accept: "application/json", "content-type": "application/json" },
        body: JSON.stringify(body),
      });
      if (!response.ok) throw new Error(`The server answered ${response.status}.`);
      return response.json();
    },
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
