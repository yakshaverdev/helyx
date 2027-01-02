// @vitest-environment happy-dom
// End-to-end tests for Cross-Platform Web Surfaces (#1226) and the Helyx.UI `widget` escape hatch:
// - `Helyx.UI` `widget` custom registry, declarative fallback, and crash boundary (`WidgetGuard`).
// - `buildWebSurfaceDocument` strict CSP (`frame-src 'none'`, `connect-src 'none'`), tag-breakout
//   escaping, and verification that inline chat `HtmlBlock` stays permanently unprivileged.
// - `createWebSurfaceHostController` allowlist enforcement, in-flight cap (4), stale token &
//   dispose/server-switch rejection, `onChange` topic allowlist, `openChat`, `toast`, live `pushTheme`.
// - `surfaceLedger` crash/hang ledger tripping after 2 failures per `(scopeKey, screenId, rev)`.
// - `WebSurfaceScreen` isolated `<iframe sandbox="allow-scripts">` (no `allow-same-origin`),
//   `event.source` enforcement, `unchanged: true` mount stability, rev reload, and blocked-rev retry.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { frameDocument } from "../../../shared/htmlFrame";
import {
  buildWebSurfaceDocument,
  createWebSurfaceHostController,
  SURFACE_MAX_IN_FLIGHT,
  WEB_SURFACE_CSP,
  type WebSurfaceHostMessage,
  type WebSurfaceTheme,
} from "../../../shared/webSurface";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";
import {
  clearSurfaceFailures,
  isSurfaceBlocked,
  recordSurfaceAttempt,
  releaseSurfaceAttempt,
  SURFACE_FAIL_LIMIT,
} from "../lib/surfaceLedger";
import type { DesktopState } from "../lib/types";
import { DeclarativeScreenView, type DesktopWidgetRegistry } from "../shell/DeclarativeScreen";
import type { ShellApi } from "../shell/regions";
import { WebSurfaceScreen } from "../shell/WebSurfaceScreen";

(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const BASE_THEME: WebSurfaceTheme = {
  scheme: "light",
  tokens: { stage: "#ffffff", ink: "#111111" },
  safeArea: { top: 0, right: 0, bottom: 0, left: 0 },
};

async function makeShellApi(overrides: {
  invoke?: (op: string, params?: Record<string, unknown>) => Promise<unknown>;
  subscribeChanges?: ShellApi["subscribeChanges"];
  state?: Partial<DesktopState>;
  openChat?: ShellApi["openChat"];
  toast?: ShellApi["toast"];
} = {}): Promise<ShellApi> {
  const base = createMockBridge();
  const snap = await base.getSnapshot();
  const baseState: DesktopState = {
    ...snap,
    server: { kind: "connected", remote: null, extensions: ["ui", "changes"] },
    server_epoch: 1,
    active_server: { kind: "local" },
    data_dir: "/tmp/helyx-test",
    ...overrides.state,
  };
  const bridge: ShellApi["bridge"] = {
    ...base,
    invoke: (overrides.invoke ?? (async () => ({}))) as ShellApi["bridge"]["invoke"],
  };
  return {
    bridge,
    state: baseState,
    thread: null,
    view: null,
    turns: [],
    pref: <T,>(_key: string) => undefined as T,
    setPref: () => {},
    cite: () => {},
    cited: new Set(),
    toast: overrides.toast ?? (() => {}),
    openScreen: () => {},
    goBack: () => {},
    canGoBack: false,
    route: { screen: "scene", params: {} },
    subscribeChanges: overrides.subscribeChanges ?? (() => () => {}),
    openChat: overrides.openChat ?? (() => {}),
    openInspector: () => {},
    newThread: () => {},
    setStripValue: () => {},
    openSettings: () => {},
    run: () => {},
  };
}

describe("Web Surface isolation, allowlist bridge, crash ledger, and Helyx.UI widget escape hatch", () => {
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    localStorage.clear();
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
  });

  it("renders registered custom widgets, falls back for unregistered widgets, and isolates throwing widgets in DeclarativeScreen", async () => {
    const api = await makeShellApi({
      invoke: async (op) => {
        if (op === "ui.render") {
          return {
            version: 1,
            screen: "home",
            topics: [],
            tree: {
              type: "screen",
              title: "Widgets",
              children: [
                {
                  type: "widget",
                  id: "w1",
                  name: "custom_badge",
                  props: { text: "Live Custom Widget" },
                  fallback: { type: "callout", title: "Should Not Render", body: "unused" },
                },
                {
                  type: "widget",
                  id: "w2",
                  name: "unknown_widget",
                  props: {},
                  fallback: { type: "callout", title: "Declarative Fallback", body: "Safe fallback body" },
                },
                {
                  type: "widget",
                  id: "w3",
                  name: "crashing_widget",
                  props: {},
                  fallback: { type: "callout", title: "Recovered Fallback", body: "Caught widget crash" },
                },
              ],
            },
          };
        }
        return {};
      },
    });

    const widgets: DesktopWidgetRegistry = {
      custom_badge: ({ props }) => <div data-testid="custom-widget">{String(props.text)}</div>,
      crashing_widget: () => {
        throw new Error("widget boom");
      },
    };

    const consoleSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      await act(async () => {
        root.render(<DeclarativeScreenView screenId="home" initialTopics={[]} api={api} widgets={widgets} />);
      });
      await vi.waitFor(() => {
        expect(host.textContent).toContain("Live Custom Widget");
      });
      expect(host.textContent).not.toContain("Should Not Render");
      expect(host.textContent).toContain("Declarative Fallback");
      expect(host.textContent).toContain("Safe fallback body");
      expect(host.textContent).toContain("Recovered Fallback");
      expect(host.textContent).toContain("Caught widget crash");
    } finally {
      consoleSpy.mockRestore();
    }
  });

  it("enforces strict CSP and tag-breakout escaping on Web Surface docs while keeping chat HtmlBlock permanently unprivileged", () => {
    const doc = buildWebSurfaceDocument({
      js: `console.log("</script><img src=x onerror=alert(1)>");`,
      css: `.x::after { content: "</style><script>alert(1)</script>"; }`,
      theme: BASE_THEME,
      channelToken: "0123456789abcdef0123456789abcdef",
      transport: "postMessage",
    });

    expect(doc).toContain(WEB_SURFACE_CSP);
    expect(WEB_SURFACE_CSP).toContain("frame-src 'none'");
    expect(WEB_SURFACE_CSP).toContain("connect-src 'none'");
    expect(WEB_SURFACE_CSP).toContain("object-src 'none'");
    expect(doc).toContain("<\\/script>");
    expect(doc).toContain("<\\/style>");
    expect(doc).not.toContain('"</script>');
    expect(doc).not.toContain('"</style>');
    expect(doc).toContain("Object.freeze(api)");

    // Inline chat HtmlBlock remains completely unprivileged with zero window.helyx bridge!
    const chatDoc = frameDocument("<p>Hello chart</p>", { stage: "#fff" }, "light");
    expect(chatDoc).not.toContain("window.helyx");
    expect(chatDoc).not.toContain("ui.surface_invoke");
    expect(chatDoc).not.toContain("__helyx_surface");
  });

  it("enforces op/topic allowlists, maxInFlight=4, token matching, and disposal on createWebSurfaceHostController", async () => {
    const posted: WebSurfaceHostMessage[] = [];
    const pendingResolvers: Array<(v: unknown) => void> = [];
    const invokeCalls: Array<{ op: string; params: Record<string, unknown> }> = [];
    const subscribedTopics: string[][] = [];
    let emitChange: ((changed: readonly string[]) => void) | null = null;
    const openedChats: Array<{ prompt?: string; newThread?: boolean }> = [];
    const toasts: string[] = [];

    const ctrl = createWebSurfaceHostController({
      screenId: "scene",
      serverIdentity: "local:/tmp/a",
      epoch: 1,
      rev: "rev-1",
      channelToken: "tok-valid",
      allowedOps: ["scene.get", "scene.update"],
      allowedTopics: ["app.scene"],
      invoke: (op, params = {}) => {
        invokeCalls.push({ op, params });
        return new Promise((resolve) => {
          pendingResolvers.push(resolve);
        });
      },
      subscribeChanges: (topics, fn) => {
        subscribedTopics.push([...topics]);
        emitChange = fn;
        return () => {
          emitChange = null;
        };
      },
      onOpenChat: (opts) => openedChats.push(opts),
      onToast: (msg) => toasts.push(msg),
      postToSurface: (msg) => posted.push(msg),
    });

    // Wrong channelToken is silently ignored.
    ctrl.handleMessage({ __helyx_surface: 1, token: "wrong", kind: "invoke", id: "bad", op: "scene.get" });
    expect(invokeCalls).toHaveLength(0);
    expect(posted).toHaveLength(0);

    // Core, control, and undeclared ops are rejected locally with `forbidden` without touching the wire.
    for (const forbidden of [
      "prompt",
      "answer",
      "set_mode",
      "product.reload",
      "pair.create",
      "ui.render",
      "kanban.delete",
    ]) {
      ctrl.handleMessage({
        __helyx_surface: 1,
        token: "tok-valid",
        kind: "invoke",
        id: `forb-${forbidden}`,
        op: forbidden,
      });
    }
    expect(invokeCalls).toHaveLength(0);
    expect(posted).toHaveLength(7);
    expect(posted.every((m) => m.kind === "invoke_error" && m.code === "forbidden")).toBe(true);
    posted.length = 0;

    // Allowlisted op routes through `ui.surface_invoke` and caps concurrent RPCs at SURFACE_MAX_IN_FLIGHT (4).
    for (let i = 1; i <= SURFACE_MAX_IN_FLIGHT + 1; i++) {
      ctrl.handleMessage({
        __helyx_surface: 1,
        token: "tok-valid",
        kind: "invoke",
        id: `c${i}`,
        op: "scene.get",
        params: { n: i },
      });
    }
    expect(invokeCalls).toHaveLength(SURFACE_MAX_IN_FLIGHT);
    expect(invokeCalls[0]).toEqual({
      op: "ui.surface_invoke",
      params: { screen: "scene", op: "scene.get", params: { n: 1 } },
    });
    expect(posted).toEqual([
      expect.objectContaining({ kind: "invoke_error", id: "c5", code: "busy" }),
    ]);
    posted.length = 0;

    // Resolving one frees a slot and returns invoke_ok.
    pendingResolvers.shift()!({ shape: "cube" });
    await vi.waitFor(() => expect(posted).toHaveLength(1));
    expect(posted[0]).toEqual({
      __helyx_surface: 1,
      token: "tok-valid",
      kind: "invoke_ok",
      id: "c1",
      result: { shape: "cube" },
    });
    posted.length = 0;

    // Topic subscription allowlist: undeclared topic ignored; allowlisted topic delivers change events.
    ctrl.handleMessage({ __helyx_surface: 1, token: "tok-valid", kind: "subscribe", topic: "app.secret" });
    expect(subscribedTopics).toHaveLength(0);
    ctrl.handleMessage({ __helyx_surface: 1, token: "tok-valid", kind: "subscribe", topic: "app.scene" });
    expect(subscribedTopics).toEqual([["app.scene"]]);
    emitChange!(["app.scene"]);
    expect(posted).toEqual([
      { __helyx_surface: 1, token: "tok-valid", kind: "change", topic: "app.scene" },
    ]);
    posted.length = 0;

    // openChat (draft-only), toast, and live pushTheme without reload.
    ctrl.handleMessage({
      __helyx_surface: 1,
      token: "tok-valid",
      kind: "open_chat",
      prompt: "Make it red",
      newThread: true,
    });
    ctrl.handleMessage({ __helyx_surface: 1, token: "tok-valid", kind: "toast", message: "Updated!" });
    ctrl.updateTheme({ ...BASE_THEME, scheme: "dark" });
    expect(openedChats).toEqual([{ prompt: "Make it red", newThread: true }]);
    expect(toasts).toEqual(["Updated!"]);
    expect(posted).toEqual([
      expect.objectContaining({ kind: "theme", theme: expect.objectContaining({ scheme: "dark" }) }),
    ]);
    posted.length = 0;

    // Dispose (reload / disconnect / server switch) tears down subscriptions and suppresses late replies!
    ctrl.dispose();
    expect(ctrl.isDisposed()).toBe(true);
    expect(emitChange).toBeNull();
    while (pendingResolvers.length > 0) pendingResolvers.shift()!({ stale: true });
    await Promise.resolve();
    ctrl.handleMessage({ __helyx_surface: 1, token: "tok-valid", kind: "invoke", id: "after", op: "scene.get" });
    expect(posted).toHaveLength(0);
  });

  it("trips surfaceLedger after 2 unresolved attempts per (scopeKey, screenId, rev) and isolates servers/revisions", () => {
    const scopeA = "local:/tmp/a";
    const scopeB = "local:/tmp/b";
    expect(isSurfaceBlocked(localStorage, scopeA, "scene", "rev1")).toBe(false);

    for (let i = 0; i < SURFACE_FAIL_LIMIT; i++) {
      recordSurfaceAttempt(localStorage, scopeA, "scene", "rev1");
    }
    expect(isSurfaceBlocked(localStorage, scopeA, "scene", "rev1")).toBe(true);
    // Different rev or different server scope is unaffected!
    expect(isSurfaceBlocked(localStorage, scopeA, "scene", "rev2")).toBe(false);
    expect(isSurfaceBlocked(localStorage, scopeB, "scene", "rev1")).toBe(false);

    // Clean unmount release decrements attempt count; manual clear resets to 0.
    releaseSurfaceAttempt(localStorage, scopeA, "scene", "rev1");
    expect(isSurfaceBlocked(localStorage, scopeA, "scene", "rev1")).toBe(false);
    recordSurfaceAttempt(localStorage, scopeA, "scene", "rev1");
    expect(isSurfaceBlocked(localStorage, scopeA, "scene", "rev1")).toBe(true);
    clearSurfaceFailures(localStorage, scopeA, "scene", "rev1");
    expect(isSurfaceBlocked(localStorage, scopeA, "scene", "rev1")).toBe(false);
  });

  it("mounts isolated iframe (sandbox=allow-scripts, no allow-same-origin), keeps mount across unchanged rev, and blocks crashing rev", async () => {
    let currentRev = "rev-aaa";
    let surfaceCalls = 0;
    const invokeCalls: Array<{ op: string; params: Record<string, unknown> }> = [];

    const api = await makeShellApi({
      invoke: async (op, params = {}) => {
        invokeCalls.push({ op, params });
        if (op === "ui.surface") {
          surfaceCalls += 1;
          if (params.have === currentRev) {
            return {
              version: 1,
              screen: "scene",
              rev: currentRev,
              unchanged: true,
              ops: ["scene.get"],
              topics: ["app.scene"],
            };
          }
          return {
            version: 1,
            screen: "scene",
            rev: currentRev,
            unchanged: false,
            js: `console.log("${currentRev}");`,
            css: `.s { color: red; }`,
            ops: ["scene.get"],
            topics: ["app.scene"],
          };
        }
        if (op === "ui.surface_invoke") {
          return { ok: true };
        }
        return {};
      },
    });

    await act(async () => {
      root.render(
        <WebSurfaceScreen
          screenId="scene"
          title="3D Scene"
          rev={currentRev}
          ops={["scene.get"]}
          topics={["app.scene"]}
          api={api}
        />,
      );
    });

    const iframe1 = await vi.waitFor(() => {
      const el = host.querySelector("iframe.web-surface-frame") as HTMLIFrameElement | null;
      expect(el).not.toBeNull();
      return el!;
    });

    // Strict isolation: allow-scripts ONLY (never allow-same-origin).
    expect(iframe1.getAttribute("sandbox")).toBe("allow-scripts");
    expect(iframe1.getAttribute("sandbox")).not.toContain("allow-same-origin");
    expect(iframe1.getAttribute("referrerpolicy")).toBe("no-referrer");
    expect(iframe1.getAttribute("srcdoc")).toContain("rev-aaa");

    // Forged postMessage from another source (not iframe.contentWindow) is ignored!
    window.dispatchEvent(
      new MessageEvent("message", {
        data: { __helyx_surface: 1, token: "anything", kind: "invoke", id: "forged", op: "scene.get" },
        source: window,
      }),
    );
    expect(invokeCalls.filter((c) => c.op === "ui.surface_invoke")).toHaveLength(0);

    // Re-rendering with same rev triggers unchanged fast-path WITHOUT remounting iframe!
    await act(async () => {
      root.render(
        <WebSurfaceScreen
          screenId="scene"
          title="3D Scene"
          rev={currentRev}
          ops={["scene.get"]}
          topics={["app.scene"]}
          api={api}
        />,
      );
    });
    expect(host.querySelector("iframe.web-surface-frame")).toBe(iframe1);

    // Updating rev fetches new bundle and remounts iframe with new srcDoc!
    currentRev = "rev-bbb";
    await act(async () => {
      root.render(
        <WebSurfaceScreen
          screenId="scene"
          title="3D Scene"
          rev={currentRev}
          ops={["scene.get"]}
          topics={["app.scene"]}
          api={api}
        />,
      );
    });
    await vi.waitFor(() => {
      const el = host.querySelector("iframe.web-surface-frame") as HTMLIFrameElement | null;
      expect(el?.getAttribute("srcdoc")).toContain("rev-bbb");
    });
    expect(surfaceCalls).toBeGreaterThanOrEqual(2);

    // Pre-blocked crashing revision renders recovery banner + "Try again" button instead of iframe!
    const badRev = "rev-crash";
    recordSurfaceAttempt(localStorage, "local:/tmp/helyx-test", "scene", badRev);
    recordSurfaceAttempt(localStorage, "local:/tmp/helyx-test", "scene", badRev);
    currentRev = badRev;

    await act(async () => {
      root.render(
        <WebSurfaceScreen
          screenId="scene"
          title="3D Scene"
          rev={badRev}
          ops={["scene.get"]}
          topics={["app.scene"]}
          api={api}
        />,
      );
    });
    // Server error/blocked state skips mounting badRev.
    await vi.waitFor(() => {
      expect(host.textContent).toContain("Skipped web surface scene");
    });
  });

  it("propagates InvokeError codes cleanly on surface invoke failure", async () => {
    const posted: WebSurfaceHostMessage[] = [];
    const ctrl = createWebSurfaceHostController({
      screenId: "scene",
      serverIdentity: "local:/tmp/a",
      epoch: 1,
      rev: "r1",
      channelToken: "t1",
      allowedOps: ["scene.update"],
      allowedTopics: [],
      invoke: async () => {
        throw new InvokeError("forbidden", "paired device is read-only");
      },
      subscribeChanges: () => () => {},
      onOpenChat: () => {},
      onToast: () => {},
      postToSurface: (m) => posted.push(m),
    });

    ctrl.handleMessage({ __helyx_surface: 1, token: "t1", kind: "invoke", id: "x1", op: "scene.update" });
    await vi.waitFor(() => expect(posted).toHaveLength(1));
    expect(posted[0]).toEqual({
      __helyx_surface: 1,
      token: "t1",
      kind: "invoke_error",
      id: "x1",
      code: "forbidden",
      message: "paired device is read-only",
    });
    ctrl.dispose();
  });
});
