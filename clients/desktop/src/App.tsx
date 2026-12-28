import { Component, useCallback, useEffect, useMemo, useState, type ReactNode } from "react";
import { bootParams } from "./lib/boot";
import { createBridge, type Bridge } from "./lib/bridge";
import { beginLaunch, enterSafeMode, leaveSafeMode } from "./lib/safeMode";
import { useProductUi } from "./lib/useProductUi";
import type { Product } from "./shell/regions";
import { Shell, type ShellUiBanner } from "./shell/Shell";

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
  { children: (safe: boolean) => ReactNode; safe: boolean; resetKey?: string | null },
  { failures: number; tripped: boolean; lastResetKey: string | null }
> {
  state = { failures: 0, tripped: false, lastResetKey: null as string | null };

  static getDerivedStateFromProps(
    props: { resetKey?: string | null },
    state: { failures: number; tripped: boolean; lastResetKey: string | null },
  ) {
    const nextKey = props.resetKey ?? null;
    if (nextKey !== state.lastResetKey) {
      return { failures: 0, tripped: false, lastResetKey: nextKey };
    }
    return null;
  }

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
  bare,
  staticProducts,
  initialSettings,
  onEnterSafeMode,
  onLeaveSafeMode,
  onBundleSha,
}: {
  bridge: Bridge;
  bare: boolean;
  staticProducts?: Product[];
  initialSettings: string | null;
  onEnterSafeMode: () => void;
  onLeaveSafeMode: () => void;
  onBundleSha: (sha: string | null) => void;
}) {
  const dynamicEnabled = !bare && staticProducts === undefined;
  const dynamic = useProductUi(bridge, dynamicEnabled);

  useEffect(() => {
    onBundleSha(dynamic.bundleSha);
  }, [dynamic.bundleSha, onBundleSha]);

  const activeProducts = bare ? NO_PRODUCTS : staticProducts ?? dynamic.products;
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
    if (dynamic.error && !dynamic.serverSafeMode) {
      return {
        kind: "error",
        message: dynamic.error,
      };
    }
    return null;
  }, [bare, dynamicEnabled, dynamic.pendingTrust, dynamic.trustCurrentServer, dynamic.error, dynamic.serverSafeMode]);

  return (
    <Shell
      key={bare ? "bare" : "full"}
      bridge={bridge}
      products={activeProducts}
      bundleKey={dynamic.bundleSha}
      uiBanner={uiBanner}
      safeMode={bare || dynamic.serverSafeMode}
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
  const [bundleSha, setBundleSha] = useState<string | null>(null);

  const onEnterSafeMode = useCallback((showRecovery = false) => {
    try {
      enterSafeMode(localStorage);
    } catch {
      // Ignore storage errors.
    }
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
    setSafe(false);
    setOpenRecovery(false);
    setAttempt((n) => n + 1);
  }, []);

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
    <SafeMode key={attempt} safe={safe} resetKey={bundleSha}>
      {(bare) => (
        <DynamicShell
          bridge={bridge}
          bare={bare}
          staticProducts={products}
          initialSettings={openRecovery ? "recovery" : null}
          onEnterSafeMode={() => onEnterSafeMode(true)}
          onLeaveSafeMode={onLeaveSafeMode}
          onBundleSha={setBundleSha}
        />
      )}
    </SafeMode>
  );
}
