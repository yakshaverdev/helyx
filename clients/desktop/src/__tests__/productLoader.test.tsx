// @vitest-environment happy-dom
// Runtime Desktop product UI loader, host React bridge, SPKI-pin remote trust,
// exact `changes.wait` contract, disconnect/crash handling, and SafeMode recovery.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import type { Bridge } from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";
import {
  MAX_BUNDLE_FAILURES,
  applyProductCss,
  clearBundleFailures,
  evaluateProductBundle,
  isBundleBlocked,
  isServerUiTrusted,
  recordBundleAttempt,
  releaseBundleAttempt,
  revokeServerUiTrust,
  trustServerUi,
} from "../lib/productLoader";
import type { DesktopState } from "../lib/types";
import { state } from "./fixtures";

function sampleBundle(label: string, opts: { crash?: boolean; outerCrash?: boolean } = {}): string {
  if (opts.outerCrash) {
    return `
      const React = require("react");
      const jsxRuntime = require("react/jsx-runtime");
      function Home() { return jsxRuntime.jsx("div", { children: ${JSON.stringify(label)} }); }
      exports.product = {
        id: "demo",
        name: ${JSON.stringify(label)},
        workspace: "canvas",
        screens: [{ id: "home", title: "Home", component: Home }],
        get commands() { throw new Error("outer shell boom"); },
      };
    `;
  }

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

/** Validates the exact server `Helyx.Changes.Extension` wire contract. */
function assertValidChangesWaitParams(params: Record<string, unknown> | undefined): void {
  const p = params ?? {};
  for (const key of Object.keys(p)) {
    if (key !== "after" && key !== "wait_ms") {
      throw new InvokeError("bad_params", `unexpected changes.wait param: ${key}`);
    }
  }
  if ("wait_ms" in p) {
    const ms = p.wait_ms;
    if (typeof ms !== "number" || !Number.isInteger(ms) || ms < 1 || ms > 50_000) {
      throw new InvokeError("bad_params", `invalid wait_ms: ${String(ms)}`);
    }
  }
  if ("after" in p) {
    const after = p.after as Record<string, unknown>;
    if (!after || typeof after !== "object" || typeof after.boot !== "string" || typeof after.revs !== "object") {
      throw new InvokeError("bad_params", "invalid after cursor");
    }
  }
}

async function flush(ticks = 6): Promise<void> {
  for (let i = 0; i < ticks; i++) {
    await act(async () => {
      await Promise.resolve();
    });
  }
}

describe("Runtime Desktop product UI loader", () => {
  let host: HTMLDivElement;
  let root: Root;
  let restoreBlobShim: (() => void) | null = null;
  let createdBlobUrls: string[] = [];
  let revokedBlobUrls: string[] = [];

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    const hdom = (window as unknown as { happyDOM?: { settings: Record<string, unknown> } }).happyDOM;
    if (hdom) {
      hdom.settings.suppressInsecureJavaScriptEnvironmentWarning = true;
      hdom.settings.enableJavaScriptEvaluation = true;
    }

    // Happy DOM does not support fetching `blob:` URLs in `<script src>`.
    // Bridge `blob:` script execution in tests while keeping production 100% pure
    // external `<script src="blob:...">` (required for packaged Tauri CSP).
    const blobs = new Map<string, Blob>();
    createdBlobUrls = [];
    revokedBlobUrls = [];
    let seq = 0;
    const origCreate = URL.createObjectURL.bind(URL);
    const origRevoke = URL.revokeObjectURL.bind(URL);
    const origAppend = document.head.appendChild.bind(document.head);

    const createSpy = vi.spyOn(URL, "createObjectURL").mockImplementation((obj) => {
      if (obj instanceof Blob) {
        const url = `blob:test-origin/${++seq}`;
        blobs.set(url, obj);
        createdBlobUrls.push(url);
        return url;
      }
      return origCreate(obj);
    });
    const revokeSpy = vi.spyOn(URL, "revokeObjectURL").mockImplementation((url) => {
      revokedBlobUrls.push(url);
      blobs.delete(url);
      origRevoke(url);
    });
    const appendSpy = vi.spyOn(document.head, "appendChild").mockImplementation(<T extends Node>(node: T): T => {
      if (node instanceof HTMLScriptElement && node.src.startsWith("blob:test-origin/")) {
        const blob = blobs.get(node.src);
        if (!blob) {
          queueMicrotask(() => node.onerror?.(new Event("error")));
          return node;
        }
        void blob.text().then((code) => {
          const exec = document.createElement("script");
          exec.textContent = code;
          origAppend(exec);
          exec.remove();
          node.onload?.(new Event("load"));
        });
        return node;
      }
      return origAppend(node);
    });
    restoreBlobShim = () => {
      appendSpy.mockRestore();
      revokeSpy.mockRestore();
      createSpy.mockRestore();
    };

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
    restoreBlobShim?.();
    restoreBlobShim = null;
    const hdom = (window as unknown as { happyDOM?: { settings: Record<string, unknown> } }).happyDOM;
    if (hdom) hdom.settings.enableJavaScriptEvaluation = false;
  });

  it("evaluates CJS bundles via blob script with shared React, validates exports, enforces host table, and manages CSS", async () => {
    const product = await evaluateProductBundle(sampleBundle("Fieldnotes"), "sha123");
    expect(product.id).toBe("demo");
    expect(product.screens).toHaveLength(1);
    expect(createdBlobUrls.length).toBeGreaterThanOrEqual(1);
    expect(revokedBlobUrls).toEqual(createdBlobUrls);

    await expect(
      evaluateProductBundle('const x = require("evil-pkg"); exports.product = { id: "a", name: "A" };', "sha_bad"),
    ).rejects.toThrow(/does not provide module "evil-pkg"/);

    await expect(
      evaluateProductBundle('exports.product = { id: "", name: "A" };', "sha_empty"),
    ).rejects.toThrow(/non-empty string `id`/);

    applyProductCss(".demo { color: red; }");
    expect(document.head.querySelector("style[data-helyx-product-css]")?.textContent).toContain("color: red");
    applyProductCss(null);
    expect(document.head.querySelector("style[data-helyx-product-css]")).toBeNull();
  });

  it("binds remote UI trust to SPKI pin and distinguishes clean disconnects from repeated crashes", () => {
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

    // Clean attempt release does not accumulate crashes.
    recordBundleAttempt(localStorage, "local:/d", "goodsha");
    releaseBundleAttempt(localStorage, "local:/d", "goodsha");
    recordBundleAttempt(localStorage, "local:/d", "goodsha");
    releaseBundleAttempt(localStorage, "local:/d", "goodsha");
    expect(isBundleBlocked(localStorage, "local:/d", "goodsha")).toBe(false);

    // Unreleased failures block after MAX_BUNDLE_FAILURES until cleared.
    for (let i = 0; i < MAX_BUNDLE_FAILURES; i++) {
      expect(isBundleBlocked(localStorage, "local:/d", "badsha")).toBe(false);
      recordBundleAttempt(localStorage, "local:/d", "badsha");
    }
    expect(isBundleBlocked(localStorage, "local:/d", "badsha")).toBe(true);
    clearBundleFailures(localStorage, "local:/d", "badsha");
    expect(isBundleBlocked(localStorage, "local:/d", "badsha")).toBe(false);
  });

  it("hot-swaps local UI using the real changes.wait contract, resets crashed Guards, and retries transient fetch errors", async () => {
    let waitResolver: ((val: Record<string, unknown>) => void) | null = null;
    let rev = 1;
    let failFirstChangesSnap = true;
    let failNextUiFetch = false;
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
      const snap = state({ data_dir: "/tmp/demo", server_epoch: 1 });
      const bridge: Bridge = {
        ...createMockBridge(),
        getSnapshot: vi.fn(async () => snap),
        onState: vi.fn(async () => () => {}),
        invoke: vi.fn(async (op: string, params?: Record<string, unknown>) => {
          if (op === "product.ui") {
            if (failNextUiFetch) {
              failNextUiFetch = false;
              throw new InvokeError("timeout", "slow link");
            }
            return currentUi;
          }
          if (op === "changes.wait") {
            assertValidChangesWaitParams(params);
            if (!params || !("after" in params)) {
              if (failFirstChangesSnap) {
                failFirstChangesSnap = false;
                throw new InvokeError("timeout", "initial changes timeout");
              }
              return { boot: "b1", revs: { "helyx.product": rev }, changed: false };
            }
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
      await flush();

      expect(host.textContent).toContain("Home stopped working");

      // Advance fake timers so the retried initial `changes.wait({})` establishes the cursor.
      vi.useFakeTimers();
      try {
        await act(async () => {
          await vi.advanceTimersByTimeAsync(2_000);
        });
        await flush();
        expect(waitResolver).not.toBeNull();

        // Push fixed bundle; first product.ui fetch times out transiently, then retry succeeds.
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
        failNextUiFetch = true;

        await act(async () => {
          waitResolver?.({ boot: "b1", revs: { "helyx.product": rev }, changed: true });
        });
        await flush();
        // Still waiting for retry after transient timeout.
        expect(host.textContent).not.toContain("FixedApp:1");

        await act(async () => {
          await vi.advanceTimersByTimeAsync(2_000);
        });
        await flush();
      } finally {
        vi.useRealTimers();
      }

      expect(host.textContent).toContain("FixedApp:1");
      expect(document.head.querySelector("style[data-helyx-product-css]")?.textContent).toContain("font-weight: 600");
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

  it("blocks remote UI until HostInfo matches tunnel remote and gates remote code behind SPKI trust", async () => {
    const executed = vi.fn();
    (globalThis as Record<string, unknown>).__test_remote_ran = executed;

    // Simulate race: remote tunnel connected BEFORE HostInfo switched away from `local`.
    let currentSnap: DesktopState = state({
      server: { kind: "connected", remote: "10.0.0.9:4443", pin: "pin-vps-1" },
      server_epoch: 2,
      active_server: { kind: "local" },
      paired_servers: [{ name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" }],
    });
    const listeners = new Set<(s: DesktopState) => void>();
    const emit = (next: DesktopState) => {
      currentSnap = next;
      for (const l of listeners) l(next);
    };

    const remoteJs = `globalThis.__test_remote_ran();\n${sampleBundle("VpsApp")}`;
    const bridge: Bridge = {
      ...createMockBridge(),
      getSnapshot: vi.fn(async () => currentSnap),
      onState: vi.fn(async (cb) => {
        listeners.add(cb);
        return () => listeners.delete(cb);
      }),
      invoke: vi.fn(async (op: string, params?: Record<string, unknown>) => {
        if (op === "product.ui") {
          return { mode: "full", status: "ready", sha: "sha_vps", unchanged: false, js: remoteJs, css: "", error: null };
        }
        if (op === "changes.wait") {
          assertValidChangesWaitParams(params);
          if (!params || !("after" in params)) return { boot: "b1", revs: { "helyx.product": 1 }, changed: false };
          return new Promise<Record<string, unknown>>(() => {});
        }
        return {};
      }) as Bridge["invoke"],
    };

    try {
      await act(async () => {
        root.render(<App bridge={bridge} />);
      });
      await flush();

      // MUST NOT have auto-trusted or evaluated remote JS during HostInfo lag.
      expect(executed).not.toHaveBeenCalled();
      expect(host.textContent).not.toContain("VpsApp:1");

      // Even when the original cached pin is trusted, a rotated/mismatched tunnel pin
      // MUST NOT inherit trust or evaluate remote JS.
      const cachedServer = { kind: "paired" as const, name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" };
      trustServerUi(localStorage, cachedServer);
      await act(async () => {
        emit(
          state({
            server: { kind: "connected", remote: "10.0.0.9:4443", pin: "pin-vps-rotated" },
            server_epoch: 2,
            active_server: cachedServer,
            paired_servers: [{ name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" }],
          }),
        );
      });
      await flush();
      expect(executed).not.toHaveBeenCalled();
      revokeServerUiTrust(localStorage, cachedServer);

      // Now HostInfo catches up with the matching paired server + authenticated SPKI pin.
      await act(async () => {
        emit(
          state({
            server: { kind: "connected", remote: "10.0.0.9:4443", pin: "pin-vps-1" },
            server_epoch: 2,
            active_server: { kind: "paired", name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" },
            paired_servers: [{ name: "vps", address: "10.0.0.9:4443", pin: "pin-vps-1" }],
          }),
        );
      });
      await flush();

      expect(executed).not.toHaveBeenCalled();
      expect(host.textContent).toContain("Trust custom UI");

      const trustBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Trust custom UI");
      expect(trustBtn).toBeTruthy();
      await act(async () => {
        trustBtn!.click();
      });
      await flush();

      expect(executed).toHaveBeenCalledTimes(1);
      expect(host.textContent).toContain("VpsApp:1");
      expect(isServerUiTrusted(localStorage, currentSnap.active_server)).toBe(true);
    } finally {
      delete (globalThis as Record<string, unknown>).__test_remote_ran;
    }
  });

  it("does not block healthy bundles after quick reconnects, holds SafeMode on outer crash, and resumes server safe mode", async () => {
    let currentSnap: DesktopState = state({ data_dir: "/tmp/demo", server_epoch: 1 });
    const listeners = new Set<(s: DesktopState) => void>();
    const emit = (next: DesktopState) => {
      currentSnap = next;
      for (const l of listeners) l(next);
    };

    let waitResolver: ((val: Record<string, unknown>) => void) | null = null;
    let currentUi: Record<string, unknown> = {
      mode: "full",
      status: "ready",
      sha: "sha_good",
      unchanged: false,
      js: sampleBundle("GoodApp"),
      css: "",
      error: null,
    };

    const restartFullCalled = vi.fn(async () => ({ mode: "full" }));
    const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    try {
      const bridge: Bridge = {
        ...createMockBridge(),
        getSnapshot: vi.fn(async () => currentSnap),
        onState: vi.fn(async (cb) => {
          listeners.add(cb);
          return () => listeners.delete(cb);
        }),
        invoke: vi.fn(async (op: string, params?: Record<string, unknown>) => {
          if (op === "product.ui") return currentUi;
          if (op === "product.restart_full") {
            currentUi = {
              mode: "full",
              status: "ready",
              sha: "sha_recovered",
              unchanged: false,
              js: sampleBundle("RecoveredApp"),
              css: "",
              error: null,
            };
            return restartFullCalled();
          }
          if (op === "changes.wait") {
            assertValidChangesWaitParams(params);
            if (!params || !("after" in params)) return { boot: "b1", revs: { "helyx.product": 1 }, changed: false };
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
      await flush();
      expect(host.textContent).toContain("GoodApp:1");

      // Disconnect and reconnect twice quickly (< 5s): healthy bundle must NOT be blocked.
      for (const epoch of [2, 3]) {
        await act(async () => {
          emit(state({ data_dir: "/tmp/demo", server: { kind: "reconnecting" }, server_epoch: epoch }));
        });
        await flush();
        await act(async () => {
          emit(state({ data_dir: "/tmp/demo", server: { kind: "connected", remote: null }, server_epoch: epoch }));
        });
        await flush();
        expect(host.textContent).toContain("GoodApp:1");
      }

      // Rapid hot swaps A -> B -> A -> B -> A within < 5s must NOT leak attempts or block A.
      let swapRev = 10;
      for (const [sha, label] of [
        ["sha_swap_b", "SwapB"],
        ["sha_good", "GoodApp"],
        ["sha_swap_b", "SwapB"],
        ["sha_good", "GoodApp"],
      ] as const) {
        currentUi = {
          mode: "full",
          status: "ready",
          sha,
          unchanged: false,
          js: sampleBundle(label),
          css: "",
          error: null,
        };
        swapRev += 1;
        await act(async () => {
          waitResolver?.({ boot: "b1", revs: { "helyx.product": swapRev }, changed: true });
        });
        await flush();
        expect(host.textContent).toContain(`${label}:1`);
      }

      // Outer SafeMode crash holds in bare safe mode (no infinite reload loop) and recovers on new fixed sha.
      currentUi = {
        mode: "full",
        status: "ready",
        sha: "sha_outer_crash",
        unchanged: false,
        js: sampleBundle("OuterBoom", { outerCrash: true }),
        css: "",
        error: null,
      };
      await act(async () => {
        waitResolver?.({ boot: "b1", revs: { "helyx.product": 2 }, changed: true });
      });
      await flush();
      expect(host.textContent).toContain("is resting. Your data is safe.");

      // Push fixed sha while still in SafeMode -> automatically recovers without user click.
      currentUi = {
        mode: "full",
        status: "ready",
        sha: "sha_after_outer",
        unchanged: false,
        js: sampleBundle("AutoRecovered"),
        css: "",
        error: null,
      };
      await act(async () => {
        waitResolver?.({ boot: "b1", revs: { "helyx.product": 3 }, changed: true });
      });
      await flush();
      expect(host.textContent).toContain("AutoRecovered:1");

      // Server enters safe mode -> error reason shown, Resume full app invokes product.restart_full.
      currentUi = {
        mode: "safe",
        status: "safe",
        sha: null,
        unchanged: false,
        js: null,
        css: null,
        error: "child crashed: worker_boom",
      };
      await act(async () => {
        waitResolver?.({ boot: "b1", revs: { "helyx.product": 4 }, changed: true });
      });
      await flush();
      expect(host.textContent).toContain("child crashed: worker_boom");

      const resumeBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Resume full app");
      expect(resumeBtn).toBeTruthy();
      await act(async () => {
        resumeBtn!.click();
      });
      await flush();
      expect(restartFullCalled).toHaveBeenCalledTimes(1);
      expect(host.textContent).toContain("RecoveredApp:1");
    } finally {
      errSpy.mockRestore();
    }
  });
});
