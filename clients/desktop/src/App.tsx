import { Component, useCallback, useEffect, useMemo, useState, type ReactNode } from "react";
import { createChangesClient, type ChangesClient } from "../../shared/changes";
import { bootParams } from "./lib/boot";
import { createBridge, type Bridge } from "./lib/bridge";
import { applyProductCss } from "./lib/productLoader";
import { beginLaunch, enterSafeMode, HEALTHY_DELAY_MS, leaveSafeMode } from "./lib/safeMode";
import type { DesktopState } from "./lib/types";
import { useProductUi, type DynamicProductUiState } from "./lib/useProductUi";
import type { Product } from "./shell/regions";
import { Shell, type ShellUiBanner } from "./shell/Shell";
import { mergeDesktopProducts, useDeclarativeUi } from "./shell/useDeclarativeUi";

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
 *
 * Only resets automatically when a strictly new, non-null `resetKey` (fixed
 * product UI bundle hash) differs from the hash that crashed, so a late crash
 * can never clear `failures` and re-enter a crash loop.
 */
class SafeMode extends Component<
  {
    children: (safe: boolean) => ReactNode;
    safe: boolean;
    resetKey?: string | null;
    onCrash?: (resetKey: string | null) => void;
  },
  { failures: number; tripped: boolean; crashedKey: string | null; lastResetKey: string | null }
> {
  state = {
    failures: 0,
    tripped: false,
    crashedKey: null as string | null,
    lastResetKey: null as string | null,
  };

  static getDerivedStateFromProps(
    props: { resetKey?: string | null },
    state: { failures: number; tripped: boolean; crashedKey: string | null; lastResetKey: string | null },
  ) {
    const nextKey = props.resetKey ?? null;
    if (
      nextKey !== null &&
      nextKey !== state.lastResetKey &&
      nextKey !== state.crashedKey &&
      (state.failures > 0 || state.tripped)
    ) {
      return { failures: 0, tripped: false, crashedKey: null, lastResetKey: nextKey };
    }
    if (nextKey !== state.lastResetKey) {
      return { lastResetKey: nextKey };
    }
    return null;
  }

  static getDerivedStateFromError(): { tripped: boolean } {
    return { tripped: true };
  }

  componentDidCatch(error: unknown) {
    console.error("The shell failed:", error);
    const key = this.props.resetKey ?? null;
    this.props.onCrash?.(key);
    this.setState((s) => ({ failures: s.failures + 1, tripped: false, crashedKey: key }));
  }

  render() {
    const failures = this.state.failures + (this.state.tripped ? 1 : 0);
    if (failures >= (this.props.safe ? 1 : 2)) {
      return (
        <div className="gate">
          <p className="gate-title">Helyx is resting. Your data is safe.</p>
          <p className="gate-text">Choose Helyx → Restore / Safe Mode…, or quit and reopen the app to recover.</p>
        </div>
      );
    }
    return this.props.children(this.props.safe || failures > 0);
  }
}

function isEditableElement(el: Element | null): boolean {
  return !!el && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || (el as HTMLElement).isContentEditable);
}

function DynamicShell({
  bridge,
  changes,
  bare,
  staticProducts,
  dynamic,
  declarativeProduct,
  resumeError,
  initialSettings,
  onEnterSafeMode,
  onLeaveSafeMode,
}: {
  bridge: Bridge;
  changes: ChangesClient;
  bare: boolean;
  staticProducts?: Product[];
  dynamic: DynamicProductUiState;
  declarativeProduct: Product | null;
  resumeError: string | null;
  initialSettings: string | null;
  onEnterSafeMode: () => void;
  onLeaveSafeMode: () => void;
}) {
  const dynamicEnabled = !bare && staticProducts === undefined;

  useEffect(() => {
    if (bare || dynamic.serverSafeMode || staticProducts !== undefined) {
      applyProductCss(null);
    } else {
      applyProductCss(dynamic.bundleCss);
    }
  }, [bare, dynamic.serverSafeMode, dynamic.bundleCss, staticProducts]);

  // Mark the active bundle healthy ONLY when the non-bare shell stays mounted
  // cleanly for HEALTHY_DELAY_MS on the same server scope and bundle SHA.
  useEffect(() => {
    if (
      bare ||
      dynamic.serverSafeMode ||
      staticProducts !== undefined ||
      !dynamic.bundleScopeKey ||
      !dynamic.bundleSha
    ) {
      return;
    }
    const scopeKey = dynamic.bundleScopeKey;
    const sha = dynamic.bundleSha;
    const timer = setTimeout(() => dynamic.markBundleHealthy(scopeKey, sha), HEALTHY_DELAY_MS);
    return () => clearTimeout(timer);
  }, [
    bare,
    dynamic.serverSafeMode,
    staticProducts,
    dynamic.bundleScopeKey,
    dynamic.bundleSha,
    dynamic.markBundleHealthy,
  ]);

  const activeProducts = useMemo(() => {
    if (bare || dynamic.serverSafeMode) return NO_PRODUCTS;
    if (staticProducts !== undefined) return staticProducts;
    return mergeDesktopProducts(dynamic.products, declarativeProduct);
  }, [bare, dynamic.serverSafeMode, staticProducts, dynamic.products, declarativeProduct]);
  const uiBanner: ShellUiBanner | null = useMemo(() => {
    if (bare || !dynamicEnabled) return null;
    if (dynamic.pendingTrust) {
      return {
        kind: "trust",
        message: `Remote server "${dynamic.pendingTrust.name}" provides a custom UI. Trust custom UI from this server?`,
        actionLabel: "Trust custom UI",
        onAction: dynamic.trustCurrentServer,
      };
    }
    if (dynamic.blockedSha && dynamic.error) {
      return {
        kind: "error",
        message: dynamic.error,
        actionLabel: "Try again",
        onAction: dynamic.retryBlockedBundle,
      };
    }
    if (dynamic.error && !dynamic.serverSafeMode) {
      return {
        kind: "error",
        message: dynamic.error,
      };
    }
    return null;
  }, [
    bare,
    dynamicEnabled,
    dynamic.pendingTrust,
    dynamic.trustCurrentServer,
    dynamic.blockedSha,
    dynamic.retryBlockedBundle,
    dynamic.error,
    dynamic.serverSafeMode,
  ]);

  const safeModeReason = resumeError ?? (dynamic.serverSafeMode ? dynamic.error : null);

  return (
    <Shell
      key={bare ? "bare" : "full"}
      bridge={bridge}
      changes={changes}
      products={activeProducts}
      bundleKey={dynamic.bundleSha}
      uiBanner={uiBanner}
      safeMode={bare || dynamic.serverSafeMode}
      safeModeReason={safeModeReason}
      initialSettings={initialSettings}
      onEnterSafeMode={onEnterSafeMode}
      onLeaveSafeMode={onLeaveSafeMode}
    />
  );
}

export function App({ bridge: given, products }: { bridge?: Bridge; products?: Product[] } = {}) {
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
  // `useProductUi` and declarative `Helyx.UI` screens inside `Shell`).
  const changes = useMemo(
    () => createChangesClient((op, params, opts) => bridge.invoke(op, params, opts), { active: false }),
    [bridge],
  );

  useEffect(() => {
    let live = true;
    let connected = false;
    let lastEpoch: number | null = null;
    const syncConnection = (state: DesktopState) => {
      if (!live) return;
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

  // Run dynamic UI subscription above `<SafeMode>` so an outer error boundary
  // crash stays connected to `changes.wait` and can recover automatically when
  // a fixed bundle hash arrives.
  const dynamic = useProductUi(bridge, !safe && products === undefined, changes);
  const declarativeProduct = useDeclarativeUi(bridge, !safe && products === undefined, changes);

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
    if (dynamic.serverSafeMode) {
      void bridge
        .invoke("product.restart_full", {})
        .then(() => dynamic.refresh())
        .catch((err) => {
          const msg = err instanceof Error ? err.message : String(err);
          setResumeError(`Could not resume server: ${msg}`);
        });
    }
  }, [bridge, dynamic]);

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
        const standalone = !sawOtherKey && !e.ctrlKey && !e.metaKey && !e.altKey && !isEditableElement(document.activeElement);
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
    <SafeMode
      key={attempt}
      safe={safe}
      resetKey={dynamic.bundleSha}
      onCrash={dynamic.markBundleCrashed}
    >
      {(bare) => (
        <DynamicShell
          bridge={bridge}
          changes={changes}
          bare={bare}
          staticProducts={products}
          dynamic={dynamic}
          declarativeProduct={declarativeProduct}
          resumeError={resumeError}
          initialSettings={openRecovery ? "recovery" : null}
          onEnterSafeMode={() => onEnterSafeMode(true)}
          onLeaveSafeMode={onLeaveSafeMode}
        />
      )}
    </SafeMode>
  );
}
