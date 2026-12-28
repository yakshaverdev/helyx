// @vitest-environment happy-dom
// Runtime Desktop product UI loader, host React bridge, SPKI-pin remote trust,
// and hot-swap error-boundary resets.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import type { Bridge } from "../lib/bridge";
import { createMockBridge } from "../lib/mock";
import {
  MAX_BUNDLE_FAILURES,
  applyProductCss,
  clearBundleFailures,
  evaluateProductBundle,
  isBundleBlocked,
  isServerUiTrusted,
  recordBundleAttempt,
  revokeServerUiTrust,
  trustServerUi,
} from "../lib/productLoader";
import type { DesktopState } from "../lib/types";
import { state } from "./fixtures";

function sampleBundle(label: string, opts: { crash?: boolean } = {}): string {
  const body = opts.crash
    ? `throw new Error("screen boom");`
    : `const [count, setCount] = React.useState(1);
       return jsxRuntime.jsxs("div", { children: [
         jsxRuntime.jsx("span", { className: "demo-label", children: ${JSON.stringify(label)} + ":" + count }),
         jsxRuntime.jsx(icons.Icon, { name: "check" }),
         jsxRuntime.jsx("button", { type: "button", onClick: () => setCount((n) => n + 1), children: "inc" })
       ]});`;

  return `
    const React = require("react");
    const jsxRuntime = require("react/jsx-runtime");
    const icons = require("@helyx/desktop-shell/shell/icons");
    function Home() { ${body} }
    exports.product = {
      id: "demo",
      name: ${JSON.stringify(label)},
      workspace: "canvas",
      screens: [{ id: "home", title: "Home", component: Home }],
    };
  `;
}

describe("Runtime Desktop product UI loader", () => {
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const hdom = (window as unknown as { happyDOM?: { settings: Record<string, unknown> } }).happyDOM;
    if (hdom) {
      hdom.settings.suppressInsecureJavaScriptEnvironmentWarning = true;
      hdom.settings.enableJavaScriptEvaluation = true;
    }
    localStorage.clear();
    applyProductCss(null);
    document.body.append((host = document.createElement("div")));
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
    applyProductCss(null);
    localStorage.clear();
    const hdom = (window as unknown as { happyDOM?: { settings: Record<string, unknown> } }).happyDOM;
    if (hdom) hdom.settings.enableJavaScriptEvaluation = false;
  });

  it("evaluates CJS bundles with shared React, validates exports, enforces host module table, and manages CSS", () => {
    const product = evaluateProductBundle(sampleBundle("Fieldnotes"), "sha123");
    expect(product.id).toBe("demo");
    expect(product.screens).toHaveLength(1);

    expect(() =>
      evaluateProductBundle('const x = require("evil-pkg"); exports.product = { id: "a", name: "A" };', "sha_bad"),
    ).toThrow(/does not provide module "evil-pkg"/);

    expect(() => evaluateProductBundle('exports.product = { id: "", name: "A" };', "sha_empty")).toThrow(
      /non-empty string `id`/,
    );

    applyProductCss(".demo { color: red; }");
    expect(document.head.querySelector("style[data-helyx-product-css]")?.textContent).toContain("color: red");
    applyProductCss(null);
    expect(document.head.querySelector("style[data-helyx-product-css]")).toBeNull();
  });

  it("binds remote UI trust to server name + SPKI pin and blocks poison bundle hashes after repeated failures", () => {
    const local = { kind: "local" as const };
    const vpsA = { kind: "paired" as const, name: "vps", address: "10.0.0.1:4443", pin: "pin-aaa" };
    const vpsRotated = { kind: "paired" as const, name: "vps", address: "10.0.0.1:4443", pin: "pin-bbb" };
    const vpsNoPin = { kind: "paired" as const, name: "vps", address: "10.0.0.1:4443" };

    expect(isServerUiTrusted(localStorage, local)).toBe(true);
    expect(isServerUiTrusted(localStorage, vpsA)).toBe(false);
    expect(trustServerUi(localStorage, vpsNoPin)).toBe(false);
    expect(trustServerUi(localStorage, vpsA)).toBe(true);
    expect(isServerUiTrusted(localStorage, vpsA)).toBe(true);
    expect(isServerUiTrusted(localStorage, vpsRotated)).toBe(false);

    revokeServerUiTrust(localStorage, vpsA);
    expect(isServerUiTrusted(localStorage, vpsA)).toBe(false);

    for (let i = 0; i < MAX_BUNDLE_FAILURES; i++) {
      expect(isBundleBlocked(localStorage, "local:/d", "badsha")).toBe(false);
      recordBundleAttempt(localStorage, "local:/d", "badsha");
    }
    expect(isBundleBlocked(localStorage, "local:/d", "badsha")).toBe(true);
    clearBundleFailures(localStorage, "local:/d", "badsha");
    expect(isBundleBlocked(localStorage, "local:/d", "badsha")).toBe(false);
  });

  it("hot-swaps local UI on changes.wait and resets a crashed screen Guard when a fixed sha arrives", async () => {
    let waitResolver: ((val: Record<string, unknown>) => void) | null = null;
    let rev = 1;
    let currentUi: Record<string, unknown> = {
      mode: "full",
      status: "ready",
      sha: "sha_crash",
      unchanged: false,
      js: sampleBundle("Broken", { crash: true }),
      css: "",
      error: null,
    };

    const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      const snap = state({ data_dir: "/tmp/demo" });
      const bridge: Bridge = {
        ...createMockBridge(),
        getSnapshot: vi.fn(async () => snap),
        onState: vi.fn(async () => () => {}),
        invoke: vi.fn(async (op: string, params?: Record<string, unknown>) => {
          if (op === "product.ui") return currentUi;
          if (op === "changes.wait") {
            if (params?.timeout_ms === 0) return { boot: "b1", revs: { "helyx.product": rev }, changed: [] };
            return new Promise<Record<string, unknown>>((resolve) => {
              waitResolver = resolve;
            });
          }
          return {};
        }) as Bridge["invoke"],
      };

      await act(async () => {
        root.render(<App bridge={bridge} />);
      });
      await act(async () => {
        await Promise.resolve();
        await Promise.resolve();
      });

      // Broken screen tripped its Guard (not a blank screen crash).
      expect(host.textContent).toContain("Home stopped working");

      // Push fixed bundle and wake changes.wait -> Guard resets and renders working React hooks.
      currentUi = {
        mode: "full",
        status: "ready",
        sha: "sha_fixed",
        unchanged: false,
        js: sampleBundle("FixedApp"),
        css: ".demo-label { font-weight: 600; }",
        error: null,
      };
      rev = 2;
      await act(async () => {
        waitResolver?.({ boot: "b1", revs: { "helyx.product": rev }, changed: ["helyx.product"] });
        await Promise.resolve();
        await Promise.resolve();
      });

      expect(host.textContent).toContain("FixedApp:1");
      const incBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "inc");
      expect(incBtn).toBeTruthy();
      await act(async () => {
        incBtn!.click();
      });
      expect(host.textContent).toContain("FixedApp:2");
    } finally {
      errSpy.mockRestore();
    }
  });

  it("gates paired remote server UI behind explicit one-time trust bound to the SPKI pin", async () => {
    const executed = vi.fn();
    (globalThis as Record<string, unknown>).__test_remote_ran = executed;

    const remoteSnap: DesktopState = state({
      active_server: { kind: "paired", name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" },
      paired_servers: [{ name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" }],
    });

    const remoteJs = `globalThis.__test_remote_ran();\n${sampleBundle("VpsApp")}`;
    const bridge: Bridge = {
      ...createMockBridge(),
      getSnapshot: vi.fn(async () => remoteSnap),
      onState: vi.fn(async () => () => {}),
      invoke: vi.fn(async (op: string, params?: Record<string, unknown>) => {
        if (op === "product.ui") {
          return { mode: "full", status: "ready", sha: "sha_vps", unchanged: false, js: remoteJs, css: "", error: null };
        }
        if (op === "changes.wait") {
          if (params?.timeout_ms === 0) return { boot: "b1", revs: { "helyx.product": 1 }, changed: [] };
          return new Promise<Record<string, unknown>>(() => {});
        }
        return {};
      }) as Bridge["invoke"],
    };

    try {
      await act(async () => {
        root.render(<App bridge={bridge} />);
      });
      await act(async () => {
        await Promise.resolve();
        await Promise.resolve();
      });

      // Untrusted remote JS MUST NOT have executed; trust prompt banner must be shown.
      expect(executed).not.toHaveBeenCalled();
      expect(host.textContent).toContain("Trust custom UI");
      expect(host.textContent).not.toContain("VpsApp:1");

      const trustBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Trust custom UI");
      expect(trustBtn).toBeTruthy();
      await act(async () => {
        trustBtn!.click();
        await Promise.resolve();
        await Promise.resolve();
      });

      expect(executed).toHaveBeenCalledTimes(1);
      expect(host.textContent).toContain("VpsApp:1");
      expect(isServerUiTrusted(localStorage, remoteSnap.active_server)).toBe(true);
    } finally {
      delete (globalThis as Record<string, unknown>).__test_remote_ran;
    }
  });
});
