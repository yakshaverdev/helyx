import { Component, useMemo, type ReactNode } from "react";
import { bootParams } from "./lib/boot";
import { createBridge } from "./lib/bridge";
import { beginLaunch } from "./lib/safeMode";
import { codingAgent } from "./products/coding_agent";
import type { Product } from "./shell/regions";
import { Shell } from "./shell/Shell";

/** The products of this app. Helyx Code is the bare shell with one product. */
const PRODUCTS: Product[] = [codingAgent];
const NO_PRODUCTS: Product[] = [];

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
    if (failures >= 2) return <div className="gate"><p className="gate-title">Helyx cannot start</p><p className="gate-text">Quit the app and open it again.</p></div>;
    return this.props.children(this.props.safe || failures > 0);
  }
}

export function App() {
  const bridge = useMemo(createBridge, []);
  const safe = useMemo(() => {
    const asked = bridge.preview && bootParams(window.location.hash).safe === "1";
    try {
      return beginLaunch(localStorage) || asked;
    } catch {
      return asked;
    }
  }, [bridge]);
  return <SafeMode safe={safe}>{(bare) => <Shell key={bare ? "bare" : "full"} bridge={bridge} products={bare ? NO_PRODUCTS : PRODUCTS} />}</SafeMode>;
}
