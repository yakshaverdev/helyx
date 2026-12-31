// Tests for #1175 on Mobile: progressive screen partitioning (0 / 1 / 2-4 / 5+
// tabs + More), workspace mode defaults, and shared pluginConfig secret safety.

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
import { createFakeMobileBridge } from "./fakeTransport";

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
