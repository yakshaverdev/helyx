import { Component, useCallback, useEffect, useMemo, useState, type ReactNode } from "react";
import { bootParams } from "./lib/boot";
import { createBridge, type Bridge } from "./lib/bridge";
import { beginLaunch, enterSafeMode, leaveSafeMode } from "./lib/safeMode";
import type { Product } from "./shell/regions";
import { Shell } from "./shell/Shell";

const NO_PRODUCTS: Product[] = [];
/** Early launch window during which holding Shift enters offline Safe Mode (#1175). */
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
class SafeMode extends Component<{ children: (safe: boolean) => ReactNode; safe: boolean }, { failures: number }> {
  state = { failures: 0 };

  static getDerivedStateFromError(): null {
    return null;
  }

  componentDidCatch(error: unknown) {
    console.error("The shell failed:", error);
    this.setState((s) => ({ failures: s.failures + 1 }));
  }

  render() {
    const { failures } = this.state;
    if (failures >= 2) {
      return (
        <div className="gate">
          <p className="gate-title">Helyx is resting. Your data is safe.</p>
          <p className="gate-text">Quit the app and hold ⇧ while opening it again to start in recovery mode.</p>
        </div>
      );
    }
    return this.props.children(this.props.safe || failures > 0);
  }
}

export function App({ bridge: given, products = NO_PRODUCTS }: { bridge?: Bridge; products?: Product[] } = {}) {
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
  const [attempt, setAttempt] = useState(0);

  // Holding ⇧ during launch enters safe mode offline without needing a network or model.
  useEffect(() => {
    if (safe) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Shift" || e.shiftKey) {
        try {
          enterSafeMode(localStorage);
        } catch {
          // Storage unavailable: still enter safe mode for this session.
        }
        setSafe(true);
      }
    };
    window.addEventListener("keydown", onKey);
    const timer = setTimeout(() => window.removeEventListener("keydown", onKey), SHIFT_BOOT_WINDOW_MS);
    return () => {
      clearTimeout(timer);
      window.removeEventListener("keydown", onKey);
    };
  }, [safe]);

  const onEnterSafeMode = useCallback(() => {
    try {
      enterSafeMode(localStorage);
    } catch {
      // Ignore storage errors.
    }
    setSafe(true);
  }, []);

  const onLeaveSafeMode = useCallback(() => {
    try {
      leaveSafeMode(localStorage);
    } catch {
      // Ignore storage errors.
    }
    setSafe(false);
    setAttempt((n) => n + 1);
  }, []);

  return (
    <SafeMode key={attempt} safe={safe}>
      {(bare) => (
        <Shell
          key={bare ? "bare" : "full"}
          bridge={bridge}
          products={bare ? NO_PRODUCTS : products}
          safeMode={bare}
          onEnterSafeMode={onEnterSafeMode}
          onLeaveSafeMode={onLeaveSafeMode}
        />
      )}
    </SafeMode>
  );
}
