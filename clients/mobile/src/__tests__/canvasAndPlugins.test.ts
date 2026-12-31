// Tests for #1175 on Mobile: progressive screen partitioning (0 / 1 / 2-4 / 5+
// tabs + More), workspace mode defaults, and shared pluginConfig secret safety.

import { readFileSync } from "node:fs";
import { join } from "node:path";
import ts from "typescript";
import { describe, expect, it, vi } from "vitest";
import {
  filterRegistryPlugins,
  missingRequiredFields,
  parsePluginDescriptors,
  partitionConfigFields,
  removalWarning,
  stripSecrets,
  type PluginDescriptor,
} from "../../../shared/pluginConfig";
import { Store } from "../lib/store";
import { canvasNavReducer, initialCanvasNav } from "../shell/canvasNav";
import {
  chatEnabledOf,
  createShellContext,
  partitionMobileScreens,
  pluginsOf,
  screensOf,
  workspaceOf,
  type Product,
  type ScreenContribution,
} from "../shell/contributions";
import { createFakeMobileBridge, MOCK_LINK } from "./fakeTransport";

const NoScreen = () => null;
const makeScreen = (n: number): ScreenContribution => ({
  id: `s${n}`,
  title: `Screen ${n}`,
  component: NoScreen,
});

describe("mobile canvas shell and plugin config", () => {
  it("partitions screens into 0/1 (no tabs), 2-4 (tabs), and 5+ (4 tabs + overflow)", () => {
    expect(partitionMobileScreens([])).toEqual({ showTabs: false, tabs: [], overflow: [] });
    expect(partitionMobileScreens([makeScreen(1)])).toEqual({ showTabs: false, tabs: [], overflow: [] });

    const four = [1, 2, 3, 4].map(makeScreen);
    expect(partitionMobileScreens(four)).toEqual({ showTabs: true, tabs: four, overflow: [] });

    const six = [1, 2, 3, 4, 5, 6].map(makeScreen);
    const part = partitionMobileScreens(six);
    expect(part.showTabs).toBe(true);
    expect(part.tabs.map((s) => s.id)).toEqual(["s1", "s2", "s3", "s4"]);
    expect(part.overflow.map((s) => s.id)).toEqual(["s5", "s6"]);
  });

  it("defaults bare mobile shell to canvas workspace and aggregates screens and plugins", () => {
    expect(workspaceOf([])).toBe("canvas");
    expect(workspaceOf([{ id: "code", word: "Code", workspace: "threads" }])).toBe("threads");
    const product: Product = {
      id: "crm",
      word: "CRM",
      screens: [makeScreen(1), makeScreen(2)],
      plugins: [{ id: "cal", name: "Calendar", description: "Events", enabled: true }],
    };
    expect(workspaceOf([product])).toBe("canvas");
    expect(chatEnabledOf([])).toBe(true);
    expect(chatEnabledOf([product])).toBe(true);
    expect(chatEnabledOf([{ ...product, chat: false }])).toBe(false);
    expect(screensOf([product]).map((s) => s.id)).toEqual(["s1", "s2"]);
    expect(pluginsOf([product]).map((p) => p.id)).toEqual(["cal"]);
  });

  it("runs mobile product toast actions once through ShellContext and surfaces async failures", async () => {
    const store = new Store({
      bridge: createFakeMobileBridge(),
      storage: { get: async () => null, set: async () => {} },
    });
    const onRestore = vi.fn();
    const openScreen = vi.fn();
    const openChat = vi.fn();
    const ctx = createShellContext(store, store.getState(), null, { openScreen, openChat });

    ctx.openScreen("notes");
    ctx.openChat({ prompt: "Summarize", newThread: true });
    expect(openScreen).toHaveBeenCalledWith("notes");
    expect(openChat).toHaveBeenCalledWith({ prompt: "Summarize", newThread: true });

    ctx.toast("Deleted note", { label: "Undo", onClick: onRestore });
    const toast = store.getState().toast;
    expect(toast?.text).toBe("Deleted note");
    expect(toast?.action?.label).toBe("Undo");
    expect(toast?.undo).toBe(false);

    expect(store.runToastAction(toast!.id)).toBe(true);
    expect(store.runToastAction(toast!.id)).toBe(false);
    expect(store.getState().toast).toBeNull();
    await Promise.resolve();
    expect(onRestore).toHaveBeenCalledTimes(1);

    ctx.toast("Broken", { label: "Retry", onClick: () => Promise.reject(new Error("failed op")) });
    const errToast = store.getState().toast!;
    store.runToastAction(errToast.id);
    await new Promise((r) => setTimeout(r, 0));
    expect(store.getState().toast?.text).toContain("failed op");

    // Store-registered shell navigation reaches every ShellContext (including turn-end hooks and sheets).
    const registeredOpenScreen = vi.fn();
    const registeredOpenChat = vi.fn();
    store.setShellNav({ openScreen: registeredOpenScreen, openChat: registeredOpenChat });
    const bareCtx = createShellContext(store, store.getState(), null);
    bareCtx.openScreen("people");
    bareCtx.openChat({ prompt: "Check inbox" });
    expect(registeredOpenScreen).toHaveBeenCalledWith("people");
    expect(registeredOpenChat).toHaveBeenCalledWith({ prompt: "Check inbox" });

    // Pairing a new server clears pending toast actions so server A callbacks never run on server B.
    const staleUndo = vi.fn();
    bareCtx.toast("Deleted on server A", { label: "Undo", onClick: staleUndo });
    const staleId = store.getState().toast!.id;
    await store.pair(MOCK_LINK);
    expect(store.getState().toast).toBeNull();
    expect(store.runToastAction(staleId)).toBe(false);
    expect(staleUndo).not.toHaveBeenCalled();
  });

  it("handles mobile canvas modal, thread selection, Back, handoff, openScreen, and chat opt-out transitions", () => {
    const ids = ["notes", "archive"];
    let nav = initialCanvasNav("notes");
    expect(nav).toEqual({
      activeScreenId: "notes",
      settingsOpen: false,
      moreOpen: false,
      chatOpen: false,
      chatThreadId: null,
    });

    // chat: false blocks both open_chat and handoff_received.
    expect(canvasNavReducer(nav, { type: "open_chat", enabled: false })).toEqual(nav);
    expect(canvasNavReducer(nav, { type: "handoff_received", enabled: false })).toEqual(nav);

    // Open chat -> select thread -> Back returns to list -> second Back closes modal.
    nav = canvasNavReducer(nav, { type: "set_settings", open: true });
    nav = canvasNavReducer(nav, { type: "open_chat", enabled: true });
    expect(nav.chatOpen).toBe(true);
    expect(nav.settingsOpen).toBe(false);

    nav = canvasNavReducer(nav, { type: "select_thread", id: "s-1" });
    expect(nav.chatThreadId).toBe("s-1");

    nav = canvasNavReducer(nav, { type: "chat_back" });
    expect(nav.chatOpen).toBe(true);
    expect(nav.chatThreadId).toBeNull();

    nav = canvasNavReducer(nav, { type: "chat_back" });
    expect(nav.chatOpen).toBe(false);

    // Handoff opens chat at the list (to present NewThreadSheet); openScreen switches screen and closes chat.
    nav = canvasNavReducer(nav, { type: "select_thread", id: "s-1" });
    nav = canvasNavReducer(nav, { type: "handoff_received", enabled: true });
    expect(nav.chatOpen).toBe(true);
    expect(nav.chatThreadId).toBeNull();

    nav = canvasNavReducer(nav, { type: "open_screen", id: "archive", screenIds: ids });
    expect(nav.activeScreenId).toBe("archive");
    expect(nav.chatOpen).toBe(false);

    // Unknown screen ID is a safe no-op.
    expect(canvasNavReducer(nav, { type: "open_screen", id: "missing", screenIds: ids })).toEqual(nav);
  });

  it("never places React hooks after an early return in App Root or CanvasRoot", () => {
    const checkNoHooksAfterReturn = (relPath: string, fnName: string) => {
      const fullPath = join(__dirname, "..", relPath);
      const src = readFileSync(fullPath, "utf8");
      const sf = ts.createSourceFile(fullPath, src, ts.ScriptTarget.Latest, true, ts.ScriptKind.TSX);
      let fn: ts.FunctionDeclaration | undefined;
      sf.forEachChild((node) => {
        if (ts.isFunctionDeclaration(node) && node.name?.text === fnName) fn = node;
      });
      expect(fn?.body, `${relPath}:${fnName}`).toBeDefined();
      let sawReturn = false;
      const containsReturn = (n: ts.Node): boolean => {
        if (ts.isReturnStatement(n)) return true;
        if (ts.isFunctionLike(n)) return false;
        return ts.forEachChild(n, containsReturn) ?? false;
      };
      const findHookCall = (n: ts.Node): string | null => {
        if (ts.isFunctionLike(n)) return null;
        if (ts.isCallExpression(n) && ts.isIdentifier(n.expression) && /^use[A-Z]/.test(n.expression.text)) {
          return n.expression.text;
        }
        return ts.forEachChild(n, findHookCall) ?? null;
      };
      for (const stmt of fn!.body!.statements) {
        if (sawReturn) {
          expect(findHookCall(stmt), `${relPath}:${fnName} hook after early return`).toBeNull();
        }
        if (containsReturn(stmt)) sawReturn = true;
      }
    };

    checkNoHooksAfterReturn("App.tsx", "Root");
    checkNoHooksAfterReturn("shell/CanvasRoot.tsx", "CanvasRoot");
  });

  it("never carries secret values in plain-text config and reports missing fields and removal blast radius", () => {
    const schema = [
      { key: "token", type: "secret" as const, label: "API Token", required: true },
      { key: "region", type: "text" as const, label: "Region", required: true },
      { key: "debug", type: "toggle" as const, label: "Debug", advanced: true },
    ];
    expect(stripSecrets(schema, { token: "raw-secret", region: "us-east", debug: true })).toEqual({
      region: "us-east",
      debug: true,
    });
    expect(stripSecrets(undefined, { api_key: "sk-1", auth_token: "t", region: "us-east" })).toEqual({
      region: "us-east",
    });
    expect(
      parsePluginDescriptors([{ id: "no-schema", name: "Raw", description: "D", enabled: true, values: { api_key: "sk-1", host: "ok" } }])[0].values,
    ).toEqual({ host: "ok" });

    const parsed = parsePluginDescriptors([
      {
        id: "p1",
        name: "Linear",
        description: "Track issues",
        enabled: true,
        config_schema: schema,
        values: { token: "leaked", region: "eu" },
        configured_secrets: ["token"],
      },
    ]);
    expect(parsed).toHaveLength(1);
    expect(parsed[0].values).toEqual({ region: "eu" });
    expect(parsed[0].configuredSecrets).toEqual(["token"]);

    const { primary, advanced } = partitionConfigFields(schema);
    expect(primary.map((f) => f.key)).toEqual(["token", "region"]);
    expect(advanced.map((f) => f.key)).toEqual(["debug"]);

    const incomplete: PluginDescriptor = {
      id: "p2",
      name: "Mail",
      description: "Inbox",
      enabled: true,
      configSchema: schema,
      values: {},
      dependents: ["Inbox screen", "Morning digest"],
    };
    expect(missingRequiredFields(incomplete)).toEqual(["API Token", "Region"]);
    expect(removalWarning(incomplete)).toContain("Inbox screen and Morning digest");

    const found = filterRegistryPlugins(
      [
        { id: "cal", name: "Calendar", description: "Meetings", job: "Schedule", source: "Helyx" },
        { id: "voice", name: "Voice", description: "Speech to text", job: "Audio", source: "Community" },
      ],
      "speech",
    );
    expect(found.map((r) => r.id)).toEqual(["voice"]);
  });
});
