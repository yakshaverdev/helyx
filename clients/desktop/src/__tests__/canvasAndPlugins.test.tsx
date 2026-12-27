// @vitest-environment happy-dom
// Behavioral tests for #1175: progressive canvas navigation (0 / 1 / 2+ screens),
// calm Guard failure card with retry, silent invisible probe guards, declarative
// Plugin Settings across all 8 typed config_schema fields + write-only secret
// handling + honest unsupported/blur/account behavior, and offline Safe Mode.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  PLUGIN_FIELD_TYPES,
  stripSecrets,
  type PluginDescriptor,
  type RegistryPlugin,
} from "../../../shared/pluginConfig";
import { App } from "../App";
import type { Bridge } from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";
import { modelCatalog } from "../lib/models";
import { leaveSafeMode } from "../lib/safeMode";
import type { MenuId } from "../lib/types";
import { PluginSettings } from "../shell/PluginSettings";
import type { Product } from "../shell/regions";
import { Frame } from "../shell/Shell";
import { NOW, state, thread } from "./fixtures";

const CATALOG = modelCatalog([
  { id: "kestrel", name: "Kestrel", harness: true, available: true, models: ["large-4"] },
]);

const FULL_SCHEMA_PLUGIN: PluginDescriptor = {
  id: "calendar",
  name: "Google Calendar",
  description: "Read upcoming events and schedule reminders.",
  source: "Helyx",
  enabled: true,
  access: ["Read calendar events", "Send reminders"],
  dependents: ["Today screen", "Daily brief"],
  configSchema: [
    { key: "api_key", type: "secret", label: "API Key", required: true, help: "Stored encrypted on the server." },
    { key: "account", type: "account", label: "Google Account" },
    { key: "export_dir", type: "folder", label: "Export folder" },
    { key: "model", type: "model", label: "Summary model" },
    { key: "sync_at", type: "schedule", label: "Sync schedule", default: "Weekdays 08:00" },
    { key: "include_declined", type: "toggle", label: "Include declined", default: false },
    {
      key: "lookahead",
      type: "select",
      label: "Lookahead",
      default: "7d",
      options: [
        { value: "1d", label: "Today" },
        { value: "7d", label: "7 days" },
      ],
    },
    { key: "calendar_id", type: "text", label: "Calendar ID", default: "primary", advanced: true },
  ],
  values: { lookahead: "7d", sync_at: "Weekdays 08:00" },
};

const REGISTRY: RegistryPlugin[] = [
  {
    id: "voice",
    name: "Voice Notes",
    description: "Transcribe and capture spoken notes.",
    job: "Capture & Voice",
    source: "Helyx",
    access: ["Microphone"],
  },
];

describe("canvas shell, calm failures, declarative Plugin Settings, and offline Safe Mode", () => {
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    leaveSafeMode(localStorage);
    window.location.hash = "";
    host = document.createElement("div");
    document.body.append(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
    leaveSafeMode(localStorage);
    window.location.hash = "";
  });

  it("progresses from 0-screen BlankCanvas to 1-screen full canvas to 2+ screen nav sidebar", async () => {
    const bridge = createMockBridge();
    const snap = state();

    // 0 screens: blank canvas, no sidebar, Settings button in titlebar.
    await act(async () => {
      root.render(<Frame bridge={bridge} products={[]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />);
    });
    expect(host.querySelector(".canvas-empty")).not.toBeNull();
    expect(host.querySelector(".sidebar")).toBeNull();
    expect(host.querySelector('.titlebar button[aria-label="Settings"]')).not.toBeNull();

    // 1 screen: renders screen directly full-window, still no sidebar.
    const oneScreen: Product = {
      id: "notes",
      name: "Fieldnotes",
      screens: [{ id: "inbox", title: "Inbox", component: () => <div className="my-screen">Inbox Body</div> }],
    };
    await act(async () => {
      root.render(<Frame bridge={bridge} products={[oneScreen]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />);
    });
    expect(host.querySelector(".my-screen")?.textContent).toBe("Inbox Body");
    expect(host.querySelector(".sidebar")).toBeNull();

    // 2+ screens: progressive screen-nav sidebar appears and switches screens.
    const twoScreens: Product = {
      id: "crm",
      name: "Orbit",
      screens: [
        { id: "people", title: "People", component: () => <div className="my-screen">People Screen</div> },
        { id: "today", title: "Today", badge: () => 3, component: () => <div className="my-screen">Today Screen</div> },
      ],
    };
    await act(async () => {
      root.render(<Frame bridge={bridge} products={[twoScreens]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />);
    });
    expect(host.querySelector(".screen-nav")).not.toBeNull();
    expect(host.querySelector(".my-screen")?.textContent).toBe("People Screen");
    const todayBtn = [...host.querySelectorAll<HTMLButtonElement>(".screen-nav button")].find((b) =>
      b.textContent?.includes("Today"),
    )!;
    expect(todayBtn.textContent).toContain("3");
    await act(async () => todayBtn.click());
    expect(host.querySelector(".my-screen")?.textContent).toBe("Today Screen");
  });

  it("renders a calm FailedPartCard on screen throws while keeping invisible inspector probes silent", async () => {
    const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});
    let shouldCrash = true;
    const flaky: Product = {
      id: "flaky",
      name: "Flaky",
      screens: [
        {
          id: "people",
          title: "People",
          component: () => {
            if (shouldCrash) throw new Error("render boom");
            return <div className="recovered">Back online</div>;
          },
        },
      ],
    };
    try {
      await act(async () => {
        root.render(
          <Frame
            bridge={createMockBridge()}
            products={[flaky]}
            state={state()}
            receivedAt={NOW * 1000}
            menu={{ current: () => {} }}
            onState={() => {}}
            onEnterSafeMode={() => {}}
          />,
        );
      });
      const card = host.querySelector(".part-error");
      expect(card).not.toBeNull();
      expect(card?.textContent).toContain("People stopped working.");
      expect(card?.textContent).toContain("Your data is safe.");
      expect(card?.textContent).toContain("Open safe mode");
      expect(card?.textContent).not.toContain("Undo last change");

      shouldCrash = false;
      const retry = [...host.querySelectorAll<HTMLButtonElement>(".part-error button")].find((b) => b.textContent === "Try again")!;
      await act(async () => retry.click());
      expect(host.querySelector(".part-error")).toBeNull();
      expect(host.querySelector(".recovered")?.textContent).toBe("Back online");

      // A failing invisible inspector probe must NOT render a stray card into `.app`.
      window.location.hash = "#thread=s1";
      const badProbe: Product = {
        id: "bad_probe",
        name: "Bad Probe",
        workspace: "threads",
        inspector: [
          {
            id: "broken",
            label: "Broken",
            icon: "file",
            detail: () => null,
            useSummary: () => {
              throw new Error("probe crash");
            },
          },
        ],
      };
      await act(async () => {
        root.render(
          <Frame
            bridge={createMockBridge()}
            products={[badProbe]}
            state={state({ threads: [thread({ session: "s1", title: "One" })] })}
            receivedAt={NOW * 1000}
            menu={{ current: () => {} }}
            onState={() => {}}
          />,
        );
      });
      expect(host.querySelector(".part-error")).toBeNull();
    } finally {
      errSpy.mockRestore();
      warnSpy.mockRestore();
    }
  });

  it("renders all 8 config_schema field types, isolates secrets, saves text on blur, confirms account, and handles unknown_op honestly", async () => {
    const ops: { op: string; params: Record<string, unknown> }[] = [];
    const base = createMockBridge();
    const bridge: Bridge = {
      ...base,
      invoke: vi.fn(async (op: string, params: Record<string, unknown> = {}) => {
        ops.push({ op, params });
        if (op === "plugins.list") return {};
        if (op === "plugins.test") return { ok: true, proof: "3 events today" };
        if (op === "plugins.connect_account") return { account: "ada@example.com" };
        return { ok: true };
      }) as Bridge["invoke"],
    };
    const toasts: string[] = [];

    expect(new Set(FULL_SCHEMA_PLUGIN.configSchema!.map((f) => f.type))).toEqual(new Set(PLUGIN_FIELD_TYPES));
    expect(stripSecrets(undefined, { api_key: "secret", region: "us-east" })).toEqual({ region: "us-east" });

    await act(async () => {
      root.render(
        <PluginSettings
          bridge={bridge}
          catalog={CATALOG}
          initialPlugins={[FULL_SCHEMA_PLUGIN]}
          initialRegistry={REGISTRY}
          toast={(m) => toasts.push(m)}
        />,
      );
    });

    // Open declarative form.
    const cfgBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Configure")!;
    await act(async () => cfgBtn.click());

    // Secret field must be masked (`type="password"`), never sent to `plugins.configure`.
    const secretInput = host.querySelector<HTMLInputElement>("#plg-calendar-api_key")!;
    expect(secretInput.type).toBe("password");
    const setVal = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    await act(async () => {
      setVal.call(secretInput, "sk-live-secret-123");
      secretInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    const saveBtn = secretInput.parentElement!.querySelector<HTMLButtonElement>("button")!;
    await act(async () => saveBtn.click());

    expect(ops.find((c) => c.op === "plugins.set_secret")).toEqual({
      op: "plugins.set_secret",
      params: { id: "calendar", key: "api_key", value: "sk-live-secret-123" },
    });
    expect(secretInput.value).toBe("");

    // Schedule input must NOT fire `plugins.configure` per keystroke — only on blur/Enter.
    const schedInput = host.querySelector<HTMLInputElement>("#plg-calendar-sync_at")!;
    const beforeCfgCount = ops.filter((c) => c.op === "plugins.configure").length;
    await act(async () => {
      setVal.call(schedInput, "Daily 09:00");
      schedInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(ops.filter((c) => c.op === "plugins.configure").length).toBe(beforeCfgCount);
    await act(async () => {
      schedInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    });
    expect(ops.filter((c) => c.op === "plugins.configure")).toHaveLength(beforeCfgCount + 1);

    // Account connection calls `plugins.connect_account` and shows confirmed identity.
    const acctBtn = host.querySelector<HTMLButtonElement>("#plg-calendar-account")!;
    await act(async () => acctBtn.click());
    expect(ops.some((c) => c.op === "plugins.connect_account")).toBe(true);
    expect(acctBtn.textContent).toBe("Connected (ada@example.com)");

    // Toggle non-secret field: must NOT include `api_key` in `plugins.configure` values.
    const toggleBtn = host.querySelector<HTMLButtonElement>("#plg-calendar-include_declined")!;
    await act(async () => toggleBtn.click());
    const lastCfg = ops.filter((c) => c.op === "plugins.configure").at(-1);
    expect(lastCfg?.params).toEqual({
      id: "calendar",
      values: { lookahead: "7d", sync_at: "Daily 09:00", account: "ada@example.com", include_declined: true },
    });

    // Advanced field hidden until "More options" is clicked.
    expect(host.querySelector("#plg-calendar-calendar_id")).toBeNull();
    const moreBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "More options")!;
    await act(async () => moreBtn.click());
    expect(host.querySelector("#plg-calendar-calendar_id")).not.toBeNull();

    // Test connection shows live proof inline.
    const testBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Test connection")!;
    await act(async () => testBtn.click());
    expect(host.querySelector(".plg-proof.ok")?.textContent).toBe("3 events today");

    // Remove shows blast-radius warning naming dependent screens before removing.
    const rmBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Remove")!;
    await act(async () => rmBtn.click());
    const warn = host.querySelector('[role="alert"]');
    expect(warn?.textContent).toContain("Today screen and Daily brief");
    const confirmRm = [...warn!.querySelectorAll<HTMLButtonElement>("button")].find((b) =>
      b.textContent?.startsWith("Remove Google Calendar"),
    )!;
    await act(async () => confirmRm.click());
    expect(ops.some((c) => c.op === "plugins.remove" && c.params.id === "calendar")).toBe(true);

    // Registry search & install.
    const searchInput = host.querySelector<HTMLInputElement>('input[aria-label="Search plugins"]')!;
    await act(async () => {
      setVal.call(searchInput, "spoken");
      searchInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    const installBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Install")!;
    await act(async () => installBtn.click());
    expect(ops.some((c) => c.op === "plugins.install" && c.params.id === "voice")).toBe(true);
    expect(toasts).toContain("Installed Voice Notes");

    // Older server returning `InvokeError("unknown_op", "unknown operation")` disables mutations honestly.
    const oldBridge: Bridge = {
      ...base,
      invoke: vi.fn(async () => {
        throw new InvokeError("unknown_op", "unknown operation");
      }) as Bridge["invoke"],
    };
    await act(async () => {
      root.render(
        <PluginSettings
          bridge={oldBridge}
          catalog={CATALOG}
          initialPlugins={[FULL_SCHEMA_PLUGIN]}
          initialRegistry={REGISTRY}
          toast={() => {}}
        />,
      );
    });
    expect(host.textContent).toContain("Plugin management is not available on this server.");
  });

  it("opens offline Recovery even with a pending snapshot, keeps repair chat in Safe Mode, and ignores normal Shift+A typing", async () => {
    let emitMenu: ((id: MenuId) => void) | null = null;
    let resolveSnapshot: ((s: ReturnType<typeof state>) => void) | null = null;
    const base = createMockBridge();
    const bridge: Bridge = {
      ...base,
      getSnapshot: vi.fn(() => new Promise<ReturnType<typeof state>>((r) => { resolveSnapshot = r; })),
      onState: vi.fn(async () => () => {}),
      onMenu: vi.fn(async (cb) => {
        emitMenu = cb;
        return () => {};
      }),
    };
    const product: Product = {
      id: "crm",
      name: "Orbit",
      screens: [{ id: "home", title: "Home", component: () => <div className="prod-home">Product Live</div> }],
    };

    await act(async () => {
      root.render(<App bridge={bridge} products={[product]} />);
    });

    // Typing a capital letter during launch window must NOT trigger Safe Mode.
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "A", shiftKey: true, bubbles: true }));
      window.dispatchEvent(new KeyboardEvent("keyup", { key: "Shift", bubbles: true }));
    });
    expect(host.querySelector(".safe-bar")).toBeNull();

    // Native "Helyx -> Restore / Safe Mode..." works offline even while snapshot is still pending.
    await act(async () => {
      emitMenu!("restore");
    });
    expect(host.querySelector(".safe-bar")?.textContent).toContain("is resting. Your data is safe.");
    expect(host.textContent).toContain("Recovery");

    // Once a snapshot arrives in Safe Mode, the repair chat (threads workspace) is available.
    await act(async () => {
      resolveSnapshot!(state());
    });
    expect(host.querySelector('[data-workspace="threads"]')).not.toBeNull();

    // Clicking "Resume full app" restores the product canvas.
    const resumeBtn = [...host.querySelectorAll<HTMLButtonElement>(".safe-bar button")].find((b) =>
      b.textContent === "Resume full app",
    )!;
    await act(async () => resumeBtn.click());
    await act(async () => {
      resolveSnapshot!(state());
    });
    expect(host.querySelector(".prod-home")?.textContent).toBe("Product Live");
  });
});
