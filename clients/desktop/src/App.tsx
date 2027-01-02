import { Component, useCallback, useEffect, useMemo, useState, type ReactNode } from "react";
import { createChangesClient, type ChangesClient } from "../../shared/changes";
import { bootParams } from "./lib/boot";
import { createBridge, type Bridge } from "./lib/bridge";
import { InvokeError } from "./lib/invoke";
import { beginLaunch, enterSafeMode, leaveSafeMode } from "./lib/safeMode";
import type { DesktopState } from "./lib/types";
import type { DesktopWidgetRegistry } from "./shell/DeclarativeScreen";
import type { Product } from "./shell/regions";
import { Shell } from "./shell/Shell";
import { useDeclarativeUi } from "./shell/useDeclarativeUi";

const NO_PRODUCTS: Product[] = [];
/** Early launch window during which holding Shift enters offline Safe Mode. */
const SHIFT_BOOT_WINDOW_MS = 1_200;
/** Tracks bridges whose startup launch has been counted so StrictMode never double-counts. */
const countedLaunches = new WeakSet<Bridge>();

/** Single bridge instance per webview so React StrictMode never attaches twice. */
let webviewBridge: Bridge | null = null;
function defaultBridge(): Bridge {
  return (webviewBridge ??= createBridge());
}

/**
 * Safe mode: a failure that the guards of the regions did not hold restarts
 * the frame as the bare shell, with no product. A second failure stops.
 */
class SafeMode extends Component<
  {
    children: (safe: boolean) => ReactNode;
    safe: boolean;
  },
  { failures: number; tripped: boolean }
> {
  state = {
    failures: 0,
    tripped: false,
  };

  static getDerivedStateFromError(): { tripped: boolean } {
    return { tripped: true };
  }

  componentDidCatch(error: unknown) {
    console.error("The shell failed:", error);
    this.setState((s) => ({ failures: s.failures + 1, tripped: false }));
  }

  render() {
    const failures = this.state.failures + (this.state.tripped ? 1 : 0);
    if (failures >= (this.props.safe ? 1 : 2)) {
      return (
        <div className="gate">
          <p className="gate-title">Helyx is resting. Your data is safe.</p>
          <p className="gate-text">
            Choose Helyx → Reload Without Product or Restore / Safe Mode…, or quit and reopen the app to recover.
          </p>
        </div>
      );
    }
    return this.props.children(this.props.safe || failures > 0);
  }
}

function isEditableElement(el: Element | null): boolean {
  return (
    !!el &&
    (el instanceof HTMLInputElement ||
      el instanceof HTMLTextAreaElement ||
      (el as HTMLElement).isContentEditable)
  );
}

interface ProductStatusReply {
  mode?: string;
  last_error?: string | null;
}

/** Watches `product.status` on `"helyx.product"` changes so Desktop surfaces server safe mode. */
function useServerSafeMode(
  bridge: Bridge,
  enabled: boolean,
  changes: ChangesClient,
): { serverSafeMode: boolean; serverError: string | null; refresh: () => void } {
  const [serverSafeMode, setServerSafeMode] = useState(false);
  const [serverError, setServerError] = useState<string | null>(null);
  const [connectedEpoch, setConnectedEpoch] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  const refresh = useCallback(() => setTick((n) => n + 1), []);

  useEffect(() => {
    if (!enabled) {
      setConnectedEpoch(null);
      setServerSafeMode(false);
      setServerError(null);
      return;
    }
    let live = true;
    const take = (state: DesktopState) => {
      if (!live) return;
      if (state.server.kind !== "connected") {
        setConnectedEpoch(null);
        return;
      }
      const key = `${state.active_server.kind}:${state.server.remote ?? "local"}:${state.server.pin ?? ""}:${state.server_epoch ?? ""}`;
      setConnectedEpoch((prev) => (prev === key ? prev : key));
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

  useEffect(() => {
    if (!enabled || !connectedEpoch) return;
    let cancelled = false;
    let unsupported = false;

    const check = async () => {
      if (cancelled || unsupported) return;
      try {
        const res = await bridge.invoke<ProductStatusReply>("product.status", {}, { timeoutMs: 10_000 });
        if (cancelled) return;
        const isSafe = res?.mode === "safe";
        setServerSafeMode(isSafe);
        setServerError(isSafe && typeof res?.last_error === "string" && res.last_error ? res.last_error : null);
      } catch (err) {
        if (cancelled) return;
        if (err instanceof InvokeError && (err.code === "unknown_op" || err.code === "unavailable")) {
          unsupported = true;
          setServerSafeMode(false);
          setServerError(null);
        }
      }
    };

    const unsub = changes.subscribe(["helyx.product"], () => {
      void check();
    });
    void check();

    return () => {
      cancelled = true;
      unsub();
    };
  }, [bridge, enabled, connectedEpoch, changes, tick]);

  return { serverSafeMode, serverError, refresh };
}

function DynamicShell({
  bridge,
  changes,
  bare,
  staticProducts,
  declarativeProduct,
  serverSafeMode,
  serverError,
  resumeError,
  initialSettings,
  onEnterSafeMode,
  onLeaveSafeMode,
}: {
  bridge: Bridge;
  changes: ChangesClient;
  bare: boolean;
  staticProducts?: Product[];
  declarativeProduct: Product | null;
  serverSafeMode: boolean;
  serverError: string | null;
  resumeError: string | null;
  initialSettings: string | null;
  onEnterSafeMode: () => void;
  onLeaveSafeMode: () => void;
}) {
  const activeProducts = useMemo(() => {
    if (bare || serverSafeMode) return NO_PRODUCTS;
    if (staticProducts !== undefined) return staticProducts;
    return declarativeProduct ? [declarativeProduct] : NO_PRODUCTS;
  }, [bare, serverSafeMode, staticProducts, declarativeProduct]);

  const safeModeReason = resumeError ?? (serverSafeMode ? serverError : null);

  return (
    <Shell
      key={bare ? "bare" : "full"}
      bridge={bridge}
      changes={changes}
      products={activeProducts}
      safeMode={bare || serverSafeMode}
      safeModeReason={safeModeReason}
      initialSettings={initialSettings}
      onEnterSafeMode={onEnterSafeMode}
      onLeaveSafeMode={onLeaveSafeMode}
    />
  );
}

export function App({
  bridge: given,
  products,
  widgets,
}: {
  bridge?: Bridge;
  products?: Product[];
  widgets?: DesktopWidgetRegistry;
} = {}) {
  const bridge = given ?? defaultBridge();
  const initialSafe = useMemo(() => {
    const asked =
      bootParams(window.location.hash).safe === "1" ||
      new URLSearchParams(window.location.search).get("safe") === "1";
    try {
      if (countedLaunches.has(bridge)) return asked;
      countedLaunches.add(bridge);
      return beginLaunch(localStorage) || asked;
    } catch {
      return asked;
    }
  }, [bridge]);
  const [safe, setSafe] = useState(initialSafe);
  const [openRecovery, setOpenRecovery] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [resumeError, setResumeError] = useState<string | null>(null);

  // Single shared `changes.wait` long-poll client per connection (reused by both
  // `useDeclarativeUi`, `WebSurfaceScreen`, and server safe-mode detection).
  const changes = useMemo(
    () => createChangesClient((op, params, opts) => bridge.invoke(op, params, opts), { active: false }),
    [bridge],
  );

  useEffect(() => {
    let live = true;
    let connected = false;
    let lastEpoch: number | null = null;
    let hostSafeApplied = false;
    const syncConnection = (state: DesktopState) => {
      if (!live) return;
      if (state.safe_boot && !hostSafeApplied) {
        hostSafeApplied = true;
        setSafe(true);
      }
      if (state.server.kind !== "connected") {
        if (connected) {
          connected = false;
          lastEpoch = null;
          changes.setActive(false);
        }
        return;
      }
      const epoch = typeof state.server_epoch === "number" ? state.server_epoch : null;
      if (!connected) {
        connected = true;
        lastEpoch = epoch;
        changes.setActive(true);
      } else if (epoch !== null && lastEpoch !== null && epoch !== lastEpoch) {
        lastEpoch = epoch;
        changes.reset();
      } else if (epoch !== null && lastEpoch === null) {
        lastEpoch = epoch;
      }
    };

    let off: (() => void) | null = null;
    bridge.getSnapshot().then(syncConnection, () => {});
    bridge.onState(syncConnection).then(
      (unlisten) => {
        if (live) off = unlisten;
        else unlisten();
      },
      () => {},
    );
    return () => {
      live = false;
      off?.();
      changes.setActive(false);
    };
  }, [bridge, changes]);

  const { serverSafeMode, serverError, refresh: refreshSafeMode } = useServerSafeMode(
    bridge,
    !safe && products === undefined,
    changes,
  );
  const declarativeProduct = useDeclarativeUi(
    bridge,
    !safe && !serverSafeMode && products === undefined,
    changes,
    widgets,
  );

  const onEnterSafeMode = useCallback((showRecovery = false) => {
    try {
      enterSafeMode(localStorage);
    } catch {
      // Ignore storage errors.
    }
    setResumeError(null);
    setSafe(true);
    setOpenRecovery(showRecovery);
    setAttempt((n) => n + 1);
  }, []);

  const onLeaveSafeMode = useCallback(() => {
    try {
      leaveSafeMode(localStorage);
    } catch {
      // Ignore storage errors.
    }
    setResumeError(null);
    setSafe(false);
    setOpenRecovery(false);
    setAttempt((n) => n + 1);
    if (serverSafeMode) {
      void bridge
        .invoke("product.restart_full", {})
        .then(() => refreshSafeMode())
        .catch((err) => {
          const msg = err instanceof Error ? err.message : String(err);
          setResumeError(`Could not resume server: ${msg}`);
        });
    }
  }, [bridge, serverSafeMode, refreshSafeMode]);

  // Native "Helyx → Restore / Safe Mode…" lives on `App` so it works offline
  // even when `Shell` is unmounted after repeated crashes.
  useEffect(() => {
    let live = true;
    let off: (() => void) | null = null;
    bridge
      .onMenu((id) => {
        if (id === "restore") onEnterSafeMode(true);
      })
      .then((unlisten) => {
        if (live) off = unlisten;
        else unlisten();
      }, () => {});
    return () => {
      live = false;
      off?.();
    };
  }, [bridge, onEnterSafeMode]);

  // Releasing a standalone Shift during launch enters safe mode offline
  // without tripping on Shift+letter typing or Shift+shortcut combos.
  useEffect(() => {
    if (safe) return;
    let sawOtherKey = false;
    const onDown = (e: KeyboardEvent) => {
      if (e.key !== "Shift") sawOtherKey = true;
    };
    const onUp = (e: KeyboardEvent) => {
      if (e.key === "Shift") {
        const standalone =
          !sawOtherKey &&
          !e.ctrlKey &&
          !e.metaKey &&
          !e.altKey &&
          !isEditableElement(document.activeElement);
        sawOtherKey = false;
        if (standalone) onEnterSafeMode(true);
      }
    };
    window.addEventListener("keydown", onDown);
    window.addEventListener("keyup", onUp);
    const timer = setTimeout(() => {
      window.removeEventListener("keydown", onDown);
      window.removeEventListener("keyup", onUp);
    }, SHIFT_BOOT_WINDOW_MS);
    return () => {
      clearTimeout(timer);
      window.removeEventListener("keydown", onDown);
      window.removeEventListener("keyup", onUp);
    };
  }, [safe, onEnterSafeMode]);

  return (
    <SafeMode key={attempt} safe={safe}>
      {(bare) => (
        <DynamicShell
          bridge={bridge}
          changes={changes}
          bare={bare}
          staticProducts={products}
          declarativeProduct={declarativeProduct}
          serverSafeMode={serverSafeMode}
          serverError={serverError}
          resumeError={resumeError}
          initialSettings={openRecovery ? "recovery" : null}
          onEnterSafeMode={() => onEnterSafeMode(true)}
          onLeaveSafeMode={onLeaveSafeMode}
        />
      )}
    </SafeMode>
  );
}
