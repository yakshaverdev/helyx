// Dynamic Desktop product UI loader hook.
//
// Subscribes to `changes.wait` on `"helyx.product"`, fetches compiled bundles
// over `product.ui`, enforces local auto-trust vs explicit per-SPKI-pin trust
// bound to the authenticated tunnel target, preserves the last working UI on
// build/eval errors, retries transient fetch failures without dropping updates,
// and cleans up product CSS on disconnect, server switch, or safe mode.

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
  releaseBundleAttempt,
  remoteTrustKey,
  trustServerUi,
} from "./productLoader";
import { HEALTHY_DELAY_MS } from "./safeMode";
import type { ActiveServer, DesktopState } from "./types";

const PRODUCT_TOPIC = "helyx.product";
const WAIT_TIMEOUT_MS = 25_000;
const PRODUCT_UI_TIMEOUT_MS = 30_000;
const INITIAL_RETRY_MS = 1_500;
const MAX_RETRY_MS = 10_000;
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
  changed?: boolean;
}

interface ConnectedTarget {
  server: ActiveServer;
  scopeKey: string;
  epoch: number | null;
}

export interface PendingRemoteTrust {
  name: string;
  address: string;
  pin: string;
}

export interface DynamicProductUiState {
  products: Product[];
  bundleSha: string | null;
  bundleCss: string | null;
  blockedSha: string | null;
  error: string | null;
  serverSafeMode: boolean;
  pendingTrust: PendingRemoteTrust | null;
  trustCurrentServer: () => void;
  retryBlockedBundle: () => void;
  markBundleCrashed: (sha: string | null) => void;
  refresh: () => void;
}

function safeStorage(): Storage | null {
  try {
    return typeof localStorage === "undefined" ? null : localStorage;
  } catch {
    return null;
  }
}

function normalizeRemoteAddr(addr: string): string {
  return addr.replace(/^\[([^\]]+)\]:(\d+)$/, "$1:$2");
}

/**
 * Resolves the authenticated connection target ONLY when `state.server`
 * (from the Rust tunnel) and `state.active_server` (from HostInfo) agree.
 *
 * This prevents a race where a remote tunnel connects before `HostInfo`
 * refreshes from `local` to `paired`, which would otherwise inherit local
 * auto-trust for remote code.
 */
function resolveConnectedTarget(state: DesktopState): ConnectedTarget | null {
  if (state.server.kind !== "connected") return null;
  const epoch = typeof state.server_epoch === "number" ? state.server_epoch : null;

  if (state.server.remote === null) {
    if (state.active_server.kind !== "local") return null;
    return {
      server: state.active_server,
      scopeKey: `local:${state.data_dir ?? ""}`,
      epoch,
    };
  }

  if (state.active_server.kind !== "paired") return null;
  const hostPin = state.active_server.pin?.trim() ?? "";
  const tunnelPin = state.server.pin?.trim() ?? "";
  if (!hostPin || !tunnelPin || tunnelPin !== hostPin) return null;
  if (normalizeRemoteAddr(state.server.remote) !== normalizeRemoteAddr(state.active_server.address)) {
    return null;
  }

  return {
    server: state.active_server,
    scopeKey: `paired:${state.active_server.name}:${tunnelPin}`,
    epoch,
  };
}

export function useProductUi(bridge: Bridge, enabled: boolean): DynamicProductUiState {
  const [products, setProducts] = useState<Product[]>(NO_PRODUCTS);
  const [bundleSha, setBundleSha] = useState<string | null>(null);
  const [bundleCss, setBundleCss] = useState<string | null>(null);
  const [blockedSha, setBlockedSha] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [serverSafeMode, setServerSafeMode] = useState(false);
  const [pendingTrust, setPendingTrust] = useState<PendingRemoteTrust | null>(null);
  const [reloadTick, setReloadTick] = useState(0);

  const [conn, setConn] = useState<ConnectedTarget | null>(null);
  const activeTargetRef = useRef<ConnectedTarget | null>(null);
  const loadedShaRef = useRef<string | null>(null);
  // Tracks an active launch attempt not yet marked healthy so clean unmounts
  // release it instead of counting disconnects as crashes.
  const pendingAttemptRef = useRef<{ scopeKey: string; sha: string; crashed: boolean } | null>(null);
  // Tracks bundles that tripped SafeMode during this session so a reconnect while
  // bare cannot erase the persisted crash record via the healthy timer.
  const crashedShasRef = useRef<Set<string>>(new Set());

  useEffect(() => {
    if (!enabled) {
      setProducts(NO_PRODUCTS);
      setBundleSha(null);
      setBundleCss(null);
      setBlockedSha(null);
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
      const next = resolveConnectedTarget(state);
      activeTargetRef.current = next;
      setConn((prev) => {
        if (!prev && !next) return prev;
        if (prev && next && prev.scopeKey === next.scopeKey && prev.epoch === next.epoch) return prev;
        return next;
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
    const target = activeTargetRef.current;
    if (!target) return;
    if (trustServerUi(safeStorage(), target.server)) {
      setPendingTrust(null);
      setReloadTick((n) => n + 1);
    }
  }, []);

  const retryBlockedBundle = useCallback(() => {
    const target = activeTargetRef.current;
    if (!target || !blockedSha) return;
    crashedShasRef.current.delete(`${target.scopeKey}::${blockedSha}`);
    clearBundleFailures(safeStorage(), target.scopeKey, blockedSha);
    setBlockedSha(null);
    setError(null);
    setReloadTick((n) => n + 1);
  }, [blockedSha]);

  const markBundleCrashed = useCallback((sha: string | null) => {
    const target = activeTargetRef.current;
    if (!target || !sha) return;
    crashedShasRef.current.add(`${target.scopeKey}::${sha}`);
    const pending = pendingAttemptRef.current;
    if (pending && pending.scopeKey === target.scopeKey && pending.sha === sha) {
      pending.crashed = true;
    } else {
      // Late crash after the healthy timer already cleared the initial attempt.
      recordBundleAttempt(safeStorage(), target.scopeKey, sha);
    }
  }, []);

  const refresh = useCallback(() => {
    setReloadTick((n) => n + 1);
  }, []);

  // Mark the active bundle healthy after it stays mounted cleanly for HEALTHY_DELAY_MS.
  // If we unmount/disconnect cleanly before HEALTHY_DELAY_MS without crashing, release
  // the in-flight attempt so rapid reconnects never permanently block a healthy bundle.
  useEffect(() => {
    if (!enabled || !conn || !bundleSha) return;
    const scope = conn.scopeKey;
    const sha = bundleSha;
    const key = `${scope}::${sha}`;
    const timer = setTimeout(() => {
      const pending = pendingAttemptRef.current;
      const crashed = crashedShasRef.current.has(key) || (pending?.scopeKey === scope && pending?.sha === sha && pending.crashed);
      if (pending && pending.scopeKey === scope && pending.sha === sha) {
        pendingAttemptRef.current = null;
      }
      if (!crashed) {
        clearBundleFailures(safeStorage(), scope, sha);
      }
    }, HEALTHY_DELAY_MS);
    return () => {
      clearTimeout(timer);
      const pending = pendingAttemptRef.current;
      if (pending && pending.scopeKey === scope && pending.sha === sha) {
        if (!pending.crashed && !crashedShasRef.current.has(key)) {
          releaseBundleAttempt(safeStorage(), scope, sha);
        }
        pendingAttemptRef.current = null;
      }
    };
  }, [enabled, conn, bundleSha]);

  useEffect(() => {
    if (!enabled || !conn) {
      setProducts(NO_PRODUCTS);
      setBundleSha(null);
      setBundleCss(null);
      setBlockedSha(null);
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

    // Reset product UI immediately on server/epoch change before pulling the new server's UI.
    setProducts(NO_PRODUCTS);
    setBundleSha(null);
    setBundleCss(null);
    setBlockedSha(null);
    setError(null);
    setServerSafeMode(false);
    setPendingTrust(null);
    loadedShaRef.current = null;
    applyProductCss(null);

    const fetchAndApply = async (): Promise<"ok" | "unsupported" | "retry"> => {
      try {
        const have = loadedShaRef.current;
        const params = have ? { have } : {};
        const res = await bridge.invoke<ProductUiReply>("product.ui", params, {
          timeoutMs: PRODUCT_UI_TIMEOUT_MS,
        });
        if (cancelled) return "ok";
        if (!res || typeof res.mode !== "string") return "unsupported";

        if (res.mode === "safe" || res.status === "safe") {
          loadedShaRef.current = null;
          applyProductCss(null);
          setProducts(NO_PRODUCTS);
          setBundleSha(null);
          setBundleCss(null);
          setBlockedSha(null);
          setServerSafeMode(true);
          setPendingTrust(null);
          setError(typeof res.error === "string" && res.error.trim() !== "" ? res.error : null);
          return "ok";
        }

        setServerSafeMode(false);
        const buildError = typeof res.error === "string" && res.error.trim() !== "" ? res.error : null;

        if (res.status === "none" && !res.sha) {
          loadedShaRef.current = null;
          applyProductCss(null);
          setProducts(NO_PRODUCTS);
          setBundleSha(null);
          setBundleCss(null);
          setBlockedSha(null);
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
          setBundleCss(null);
          setBlockedSha(null);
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
          setBlockedSha(sha);
          setError(`Skipped product UI bundle ${sha.slice(0, 8)} after repeated load crashes. Fix the UI or retry.`);
          return "ok";
        }

        if (typeof res.js !== "string" || res.js === "") {
          setError(buildError);
          return "ok";
        }

        recordBundleAttempt(store, scopeKey, sha);
        try {
          const product = await evaluateProductBundle(res.js, sha);
          if (cancelled) {
            releaseBundleAttempt(store, scopeKey, sha);
            return "ok";
          }
          const css = typeof res.css === "string" ? res.css : null;
          // Release any previous un-crashed in-flight attempt before overwriting so
          // rapid hot swaps (A -> B -> A) never leak attempts and falsely block A.
          const prevPending = pendingAttemptRef.current;
          if (
            prevPending &&
            !prevPending.crashed &&
            !crashedShasRef.current.has(`${prevPending.scopeKey}::${prevPending.sha}`) &&
            (prevPending.scopeKey !== scopeKey || prevPending.sha !== sha)
          ) {
            releaseBundleAttempt(store, prevPending.scopeKey, prevPending.sha);
          }
          pendingAttemptRef.current = {
            scopeKey,
            sha,
            crashed: crashedShasRef.current.has(`${scopeKey}::${sha}`),
          };
          loadedShaRef.current = sha;
          setBlockedSha(null);
          setBundleCss(css);
          setProducts([product]);
          setBundleSha(sha);
          setError(buildError);
        } catch (err) {
          if (cancelled) {
            releaseBundleAttempt(store, scopeKey, sha);
            return "ok";
          }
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
    const sleep = (ms: number) =>
      new Promise<void>((resolve) => {
        timer = setTimeout(() => {
          timer = null;
          resolve();
        }, ms);
      });

    const fetchUntilDone = async (): Promise<"ok" | "unsupported" | "cancelled"> => {
      let delay = INITIAL_RETRY_MS;
      while (!cancelled) {
        const res = await fetchAndApply();
        if (cancelled) return "cancelled";
        if (res === "ok" || res === "unsupported") return res;
        await sleep(delay);
        delay = Math.min(delay * 2, MAX_RETRY_MS);
      }
      return "cancelled";
    };

    const runLoop = async () => {
      let boot: string | undefined;
      let revs: Record<string, number> | undefined;
      let changesUnsupported = false;

      // Capture the initial `changes.wait` cursor (empty params = immediate snapshot)
      // BEFORE pulling `product.ui` so a reload landing between fetch and long-poll
      // is never missed. Transient errors are retried in the loop below.
      try {
        const snap = await bridge.invoke<ChangesWaitReply>("changes.wait", {}, { timeoutMs: 10_000 });
        if (cancelled) return;
        if (snap && typeof snap.boot === "string" && snap.revs && typeof snap.revs === "object") {
          boot = snap.boot;
          revs = snap.revs;
        }
      } catch (err) {
        if (cancelled) return;
        if (err instanceof InvokeError && (err.code === "unknown_op" || err.code === "bad_params")) {
          changesUnsupported = true;
        }
      }

      const initial = await fetchUntilDone();
      if (cancelled || initial !== "ok" || changesUnsupported) return;

      let waitRetryMs = INITIAL_RETRY_MS;
      while (!cancelled) {
        try {
          if (boot === undefined || revs === undefined) {
            // Retry the initial snapshot with backoff after a transient boot timeout,
            // then catch up with `product.ui` once the cursor is established.
            const snap = await bridge.invoke<ChangesWaitReply>("changes.wait", {}, { timeoutMs: 10_000 });
            if (cancelled) return;
            if (!snap || typeof snap.boot !== "string" || !snap.revs || typeof snap.revs !== "object") {
              await sleep(waitRetryMs);
              waitRetryMs = Math.min(waitRetryMs * 2, MAX_RETRY_MS);
              continue;
            }
            waitRetryMs = INITIAL_RETRY_MS;
            const catchup = await fetchUntilDone();
            if (catchup !== "ok") return;
            boot = snap.boot;
            revs = snap.revs;
            continue;
          }

          const waitParams: Record<string, unknown> = {
            after: { boot, revs },
            wait_ms: WAIT_TIMEOUT_MS,
          };

          const waitRes = await bridge.invoke<ChangesWaitReply>("changes.wait", waitParams, {
            timeoutMs: WAIT_TIMEOUT_MS + 10_000,
          });
          if (cancelled) return;
          if (!waitRes || typeof waitRes.boot !== "string" || !waitRes.revs || typeof waitRes.revs !== "object") {
            return;
          }
          waitRetryMs = INITIAL_RETRY_MS;

          const bootChanged = waitRes.boot !== boot;
          const prevRev = revs[PRODUCT_TOPIC];
          const nextRev = waitRes.revs[PRODUCT_TOPIC];
          const productChanged = bootChanged || nextRev !== prevRev;

          if (productChanged) {
            const status = await fetchUntilDone();
            if (status !== "ok") return;
          }

          // Advance cursor ONLY after any triggered product.ui fetch succeeds.
          boot = waitRes.boot;
          revs = waitRes.revs;
        } catch (err) {
          if (cancelled) return;
          if (err instanceof InvokeError && (err.code === "unknown_op" || err.code === "bad_params")) return;
          await sleep(waitRetryMs);
          waitRetryMs = Math.min(waitRetryMs * 2, MAX_RETRY_MS);
        }
      }
    };

    void runLoop();

    return () => {
      cancelled = true;
      if (timer !== null) clearTimeout(timer);
    };
  }, [bridge, enabled, conn, reloadTick]);

  return {
    products,
    bundleSha,
    bundleCss,
    blockedSha,
    error,
    serverSafeMode,
    pendingTrust,
    trustCurrentServer,
    retryBlockedBundle,
    markBundleCrashed,
    refresh,
  };
}
