// Dynamic Desktop product UI loader hook.
//
// Subscribes to `changes.wait` on `"helyx.product"`, fetches compiled bundles
// over `product.ui`, enforces local auto-trust vs explicit per-SPKI-pin trust
// for paired remote servers, preserves the last working UI on build/eval
// errors, and cleans up product CSS on disconnect, server switch, or safe mode.

import { useCallback, useEffect, useRef, useState } from "react";
import type { Product } from "../shell/regions";
import type { Bridge } from "./bridge";
import { InvokeError } from "./invoke";
import {
  applyProductCss,
  clearBundleFailures,
  evaluateProductBundle,
  isBundleBlocked,
  isServerUiTrusted,
  recordBundleAttempt,
  remoteTrustKey,
  trustServerUi,
} from "./productLoader";
import { HEALTHY_DELAY_MS } from "./safeMode";
import type { ActiveServer, DesktopState } from "./types";

const PRODUCT_TOPIC = "helyx.product";
const WAIT_TIMEOUT_MS = 25_000;
const RETRY_DELAY_MS = 1_500;
const NO_PRODUCTS: Product[] = [];

interface ProductUiReply {
  mode?: string;
  status?: string;
  sha?: string | null;
  unchanged?: boolean;
  js?: string | null;
  css?: string | null;
  error?: string | null;
}

interface ChangesWaitReply {
  boot?: string;
  revs?: Record<string, number>;
  changed?: string[];
}

export interface PendingRemoteTrust {
  name: string;
  address: string;
  pin: string;
}

export interface DynamicProductUiState {
  products: Product[];
  bundleSha: string | null;
  error: string | null;
  serverSafeMode: boolean;
  pendingTrust: PendingRemoteTrust | null;
  trustCurrentServer: () => void;
}

function safeStorage(): Storage | null {
  try {
    return typeof localStorage === "undefined" ? null : localStorage;
  } catch {
    return null;
  }
}

function serverScopeKey(state: DesktopState): string {
  const s = state.active_server;
  if (s.kind === "local") return `local:${state.data_dir ?? ""}`;
  return `paired:${s.name}:${s.pin ?? ""}`;
}

export function useProductUi(bridge: Bridge, enabled: boolean): DynamicProductUiState {
  const [products, setProducts] = useState<Product[]>(NO_PRODUCTS);
  const [bundleSha, setBundleSha] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [serverSafeMode, setServerSafeMode] = useState(false);
  const [pendingTrust, setPendingTrust] = useState<PendingRemoteTrust | null>(null);
  const [trustTick, setTrustTick] = useState(0);

  const [conn, setConn] = useState<{ connected: boolean; server: ActiveServer; scopeKey: string } | null>(null);
  const activeServerRef = useRef<ActiveServer | null>(null);
  const loadedShaRef = useRef<string | null>(null);

  useEffect(() => {
    if (!enabled) {
      setProducts(NO_PRODUCTS);
      setBundleSha(null);
      setError(null);
      setServerSafeMode(false);
      setPendingTrust(null);
      loadedShaRef.current = null;
      applyProductCss(null);
      return;
    }

    let live = true;
    const take = (state: DesktopState) => {
      if (!live) return;
      const connected = state.server.kind === "connected";
      const scopeKey = serverScopeKey(state);
      activeServerRef.current = state.active_server;
      setConn((prev) => {
        if (prev && prev.connected === connected && prev.scopeKey === scopeKey) return prev;
        return { connected, server: state.active_server, scopeKey };
      });
    };

    let off: (() => void) | null = null;
    bridge.getSnapshot().then(take, () => {});
    bridge.onState(take).then(
      (unlisten) => {
        if (live) off = unlisten;
        else unlisten();
      },
      () => {},
    );

    return () => {
      live = false;
      off?.();
    };
  }, [bridge, enabled]);

  const trustCurrentServer = useCallback(() => {
    const server = activeServerRef.current;
    if (!server) return;
    if (trustServerUi(safeStorage(), server)) {
      setPendingTrust(null);
      setTrustTick((n) => n + 1);
    }
  }, []);

  // Mark the active bundle healthy after it stays mounted cleanly for HEALTHY_DELAY_MS.
  useEffect(() => {
    if (!enabled || !conn?.connected || !bundleSha) return;
    const scope = conn.scopeKey;
    const sha = bundleSha;
    const timer = setTimeout(() => clearBundleFailures(safeStorage(), scope, sha), HEALTHY_DELAY_MS);
    return () => clearTimeout(timer);
  }, [enabled, conn?.connected, conn?.scopeKey, bundleSha]);

  useEffect(() => {
    if (!enabled || !conn || !conn.connected) {
      setProducts(NO_PRODUCTS);
      setBundleSha(null);
      setError(null);
      setServerSafeMode(false);
      setPendingTrust(null);
      loadedShaRef.current = null;
      applyProductCss(null);
      return;
    }

    let cancelled = false;
    const server = conn.server;
    const scopeKey = conn.scopeKey;

    // Reset product UI immediately on server change before pulling the new server's UI.
    setProducts(NO_PRODUCTS);
    setBundleSha(null);
    setError(null);
    setServerSafeMode(false);
    setPendingTrust(null);
    loadedShaRef.current = null;
    applyProductCss(null);

    const fetchAndApply = async (): Promise<"ok" | "unsupported" | "retry"> => {
      try {
        const have = loadedShaRef.current;
        const params = have ? { have } : {};
        const res = await bridge.invoke<ProductUiReply>("product.ui", params, { timeoutMs: 15_000 });
        if (cancelled) return "ok";
        if (!res || typeof res.mode !== "string") return "unsupported";

        if (res.mode === "safe" || res.status === "safe") {
          loadedShaRef.current = null;
          applyProductCss(null);
          setProducts(NO_PRODUCTS);
          setBundleSha(null);
          setServerSafeMode(true);
          setPendingTrust(null);
          setError(typeof res.error === "string" ? res.error : null);
          return "ok";
        }

        setServerSafeMode(false);
        const buildError = typeof res.error === "string" && res.error.trim() !== "" ? res.error : null;

        if (res.status === "none" && !res.sha) {
          loadedShaRef.current = null;
          applyProductCss(null);
          setProducts(NO_PRODUCTS);
          setBundleSha(null);
          setPendingTrust(null);
          setError(buildError);
          return "ok";
        }

        const sha = typeof res.sha === "string" && res.sha !== "" ? res.sha : null;
        if (!sha) {
          setError(buildError);
          return "ok";
        }

        if (!isServerUiTrusted(safeStorage(), server)) {
          loadedShaRef.current = null;
          applyProductCss(null);
          setProducts(NO_PRODUCTS);
          setBundleSha(null);
          setError(null);
          if (server.kind === "paired" && remoteTrustKey(server)) {
            setPendingTrust({ name: server.name, address: server.address, pin: server.pin! });
          } else {
            setPendingTrust(null);
          }
          return "ok";
        }

        setPendingTrust(null);

        if (res.unchanged) {
          setError(buildError);
          return "ok";
        }

        const store = safeStorage();
        if (isBundleBlocked(store, scopeKey, sha)) {
          setError(`Skipped product UI bundle ${sha.slice(0, 8)} after repeated load crashes. Fix the UI or reload.`);
          return "ok";
        }

        if (typeof res.js !== "string" || res.js === "") {
          setError(buildError);
          return "ok";
        }

        recordBundleAttempt(store, scopeKey, sha);
        try {
          const product = evaluateProductBundle(res.js, sha);
          if (cancelled) return "ok";
          applyProductCss(typeof res.css === "string" ? res.css : null);
          loadedShaRef.current = sha;
          setProducts([product]);
          setBundleSha(sha);
          setError(buildError);
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          setError(`Product UI failed to load: ${msg}`);
        }
        return "ok";
      } catch (err) {
        if (cancelled) return "ok";
        if (err instanceof InvokeError && (err.code === "unknown_op" || err.code === "unavailable")) {
          return "unsupported";
        }
        return "retry";
      }
    };

    let timer: ReturnType<typeof setTimeout> | null = null;

    const runLoop = async () => {
      let boot: string | undefined;
      let revs: Record<string, number> | undefined;
      let changesSupported = false;

      // Capture the initial `changes.wait` cursor BEFORE pulling `product.ui` so
      // a reload landing between the initial fetch and the first long-poll is never missed.
      try {
        const snap = await bridge.invoke<ChangesWaitReply>(
          "changes.wait",
          { topics: [PRODUCT_TOPIC], timeout_ms: 0 },
          { timeoutMs: 10_000 },
        );
        if (cancelled) return;
        if (snap && typeof snap.boot === "string" && snap.revs && typeof snap.revs === "object") {
          boot = snap.boot;
          revs = snap.revs;
          changesSupported = true;
        }
      } catch (err) {
        if (cancelled) return;
        if (err instanceof InvokeError && err.code === "unknown_op") {
          await fetchAndApply();
          return;
        }
      }

      const initial = await fetchAndApply();
      if (cancelled || initial === "unsupported" || !changesSupported) return;

      while (!cancelled) {
        try {
          const waitParams: Record<string, unknown> = {
            topics: [PRODUCT_TOPIC],
            timeout_ms: WAIT_TIMEOUT_MS,
          };
          if (boot !== undefined && revs !== undefined) {
            waitParams.since = { boot, revs };
          }

          const waitRes = await bridge.invoke<ChangesWaitReply>("changes.wait", waitParams, {
            timeoutMs: WAIT_TIMEOUT_MS + 10_000,
          });
          if (cancelled) return;
          if (!waitRes || typeof waitRes.boot !== "string" || !waitRes.revs || typeof waitRes.revs !== "object") {
            return;
          }

          const bootChanged = boot !== undefined && waitRes.boot !== undefined && waitRes.boot !== boot;
          const prevRev = revs?.[PRODUCT_TOPIC];
          const nextRev = waitRes.revs?.[PRODUCT_TOPIC];
          const changed =
            bootChanged ||
            (Array.isArray(waitRes.changed) && waitRes.changed.includes(PRODUCT_TOPIC)) ||
            (prevRev !== undefined && nextRev !== undefined && nextRev !== prevRev);

          if (typeof waitRes.boot === "string") boot = waitRes.boot;
          if (waitRes.revs && typeof waitRes.revs === "object") revs = waitRes.revs;

          if (changed) {
            const status = await fetchAndApply();
            if (status === "unsupported") return;
          }
        } catch (err) {
          if (cancelled) return;
          if (err instanceof InvokeError && err.code === "unknown_op") return;
          await new Promise<void>((resolve) => {
            timer = setTimeout(resolve, RETRY_DELAY_MS);
          });
        }
      }
    };

    void runLoop();

    return () => {
      cancelled = true;
      if (timer !== null) clearTimeout(timer);
    };
  }, [bridge, enabled, conn, trustTick]);

  return {
    products,
    bundleSha,
    error,
    serverSafeMode,
    pendingTrust,
    trustCurrentServer,
  };
}
