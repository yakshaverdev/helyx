// @vitest-environment happy-dom
// Behavioral tests for #1175: progressive canvas navigation (0 / 1 / 2+ screens),
// calm Guard failure card with retry, silent invisible probe guards, declarative
// Plugin Settings across all 8 typed config_schema fields + write-only secret
// handling + honest unsupported/blur/account behavior, and offline Safe Mode.

import { act, useEffect, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  PLUGIN_FIELD_TYPES,
  parsePluginDescriptors,
  stripSecrets,
  type PluginDescriptor,
  type RegistryPlugin,
} from "../../../shared/pluginConfig";
import { App } from "../App";
import type { Bridge } from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createChangesClient } from "../../../shared/changes";
import { UiBlockView } from "../shell/Transcript";
import { createMockBridge } from "../lib/mock";
import { modelCatalog } from "../lib/models";
import { leaveSafeMode } from "../lib/safeMode";
import type { MenuId } from "../lib/types";
import { PluginSettings } from "../shell/PluginSettings";
import type { Product } from "../shell/regions";
import { Frame } from "../shell/Shell";
import { NOW, state, thread, view as makeView } from "./fixtures";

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

    // Typing a capital letter (full Shift down -> A -> Shift up) during launch window must NOT trigger Safe Mode.
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "Shift", shiftKey: true, bubbles: true }));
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

  it("isolates concurrent plugin writes, flushes dirty draft on unmount, and handles ok:false test and schemaless secrets", async () => {
    expect(
      parsePluginDescriptors([{ id: "p", name: "P", description: "D", enabled: true, values: { api_key: "sk-1", region: "us" } }])[0].values,
    ).toEqual({ region: "us" });

    let resolveAccount!: (v: { account: string }) => void;
    const rejectSchedules: ((e: Error) => void)[] = [];
    const ops: { op: string; params: Record<string, unknown> }[] = [];
    const base = createMockBridge();
    const bridge: Bridge = {
      ...base,
      invoke: vi.fn((op: string, params: Record<string, unknown> = {}) => {
        ops.push({ op, params });
        if (op === "plugins.list") return Promise.resolve({});
        if (op === "plugins.connect_account") return new Promise((r) => { resolveAccount = r; });
        if (op === "plugins.test") return Promise.resolve({ ok: false });
        const sched = (params.values as Record<string, unknown> | undefined)?.sync_at;
        if (op === "plugins.configure" && (sched === "BAD-1" || sched === "BAD-2")) {
          return new Promise((_, rej) => { rejectSchedules.push(rej); });
        }
        return Promise.resolve({ ok: true });
      }) as Bridge["invoke"],
    };

    await act(async () => {
      root.render(
        <PluginSettings
          bridge={bridge}
          catalog={CATALOG}
          initialPlugins={[FULL_SCHEMA_PLUGIN]}
          initialRegistry={[]}
          toast={() => {}}
        />,
      );
    });
    const cfgBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Configure")!;
    await act(async () => cfgBtn.click());

    // 1. Concurrent account connect must NOT overwrite a folder saved while sign-in is pending.
    const setVal = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    await act(async () => host.querySelector<HTMLButtonElement>("#plg-calendar-account")!.click());
    const folderInput = host.querySelector<HTMLInputElement>("#plg-calendar-export_dir")!;
    await act(async () => {
      setVal.call(folderInput, "/new-folder");
      folderInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => folderInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true })));
    await act(async () => resolveAccount({ account: "ada@example.com" }));
    expect(host.querySelector<HTMLInputElement>("#plg-calendar-export_dir")!.value).toBe("/new-folder");
    expect(host.querySelector<HTMLButtonElement>("#plg-calendar-account")!.textContent).toBe("Connected (ada@example.com)");

    // 2. Two overlapping invalid schedule saves + an independent toggle must roll back to the last confirmed value.
    const schedInput = host.querySelector<HTMLInputElement>("#plg-calendar-sync_at")!;
    await act(async () => {
      setVal.call(schedInput, "BAD-1");
      schedInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => schedInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true })));
    await act(async () => {
      setVal.call(schedInput, "BAD-2");
      schedInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => schedInput.dispatchEvent(new FocusEvent("focusout", { bubbles: true })));
    await act(async () => host.querySelector<HTMLButtonElement>('button[aria-label="Enable Google Calendar"]')!.click());
    await act(async () => {
      rejectSchedules[0](new Error("invalid 1"));
      rejectSchedules[1](new Error("invalid 2"));
    });
    expect(host.querySelector<HTMLInputElement>("#plg-calendar-sync_at")!.value).toBe("Weekdays 08:00");

    // 3. `{ ok: false }` test with no proof shows "Connection failed", never "Connected".
    const testBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Test connection")!;
    await act(async () => testBtn.click());
    expect(host.querySelector(".plg-proof.bad")?.textContent).toBe("Connection failed");

    // 4. Unmounting flushes a dirty typed draft so closing Settings via Escape does not discard it.
    await act(async () => {
      setVal.call(schedInput, "Daily 10:00");
      schedInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => root.unmount());
    expect(
      ops.some((c) => c.op === "plugins.configure" && (c.params.values as Record<string, unknown> | undefined)?.sync_at === "Daily 10:00"),
    ).toBe(true);
  });

  it("recovers from a single unguarded product crash into Safe Mode instead of stopping at the dead-end gate", async () => {
    const errSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    const base = createMockBridge();
    const bridge: Bridge = {
      ...base,
      getSnapshot: vi.fn(async () => state()),
      onState: vi.fn(async () => () => {}),
      onMenu: vi.fn(async () => () => {}),
    };
    const crashingProduct: Product = {
      id: "bad",
      name: "Broken",
      get screens(): Product["screens"] {
        throw new Error("product exploded outside region guard");
      },
    };
    try {
      await act(async () => {
        root.render(<App bridge={bridge} products={[crashingProduct]} />);
      });
      expect(host.querySelector(".safe-bar")).not.toBeNull();
      expect(host.querySelector(".gate-title")).toBeNull();
      expect(host.querySelector('[data-workspace="threads"]')).not.toBeNull();
    } finally {
      errSpy.mockRestore();
    }
  });

  it("runs product toast actions once, navigates with openScreen, and toggles canvas chat with opt-out and Safe Mode override", async () => {
    const bridge = createMockBridge();
    const snap = state({ threads: [thread({ session: "s-1", title: "Tidy notes" })] });
    const undoClick = vi.fn();
    let liveApi: import("../shell/regions").ShellApi | null = null;

    const notesProduct: Product = {
      id: "notes",
      name: "Notes",
      screens: [
        {
          id: "list",
          title: "Notes",
          component: ({ api }) => {
            liveApi = api;
            return (
              <div className="notes-screen">
                <button
                  type="button"
                  className="trigger-toast"
                  onClick={() => api.toast("Deleted note", { label: "Undo", onClick: undoClick })}
                >
                  Delete
                </button>
                <button type="button" className="go-archive" onClick={() => api.openScreen("archive")}>
                  Archive
                </button>
                <button
                  type="button"
                  className="ask-agent"
                  onClick={() => api.openChat({ prompt: "Summarize my notes", newThread: true })}
                >
                  Ask
                </button>
              </div>
            );
          },
        },
        {
          id: "archive",
          title: "Archive",
          component: () => <div className="archive-screen">Archived notes</div>,
        },
      ],
    };

    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[notesProduct]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });

    // 1. Product toast action actually runs on click and dismisses the toast.
    await act(async () => host.querySelector<HTMLButtonElement>(".trigger-toast")!.click());
    const toastBtn = host.querySelector<HTMLButtonElement>(".toast button");
    expect(toastBtn?.textContent?.trim()).toBe("Undo");
    await act(async () => toastBtn!.click());
    expect(undoClick).toHaveBeenCalledTimes(1);
    expect(host.querySelector(".toast")).toBeNull();

    // Rejected async action surfaces an error toast instead of unhandled rejection.
    await act(async () => {
      liveApi!.toast("Retryable", { label: "Retry", onClick: () => Promise.reject(new Error("boom")) });
    });
    await act(async () => host.querySelector<HTMLButtonElement>(".toast button")!.click());
    await act(async () => {
      await Promise.resolve();
    });
    expect(host.querySelector(".toast")?.textContent).toContain("boom");

    // 2. Canvas chat starts closed, opens via titlebar button or openChat({ prompt }), and closes on Escape.
    expect(host.querySelector('aside[aria-label="Chat"]')).toBeNull();
    const chatToggle = host.querySelector<HTMLButtonElement>('.titlebar button[aria-label="Chat"]');
    expect(chatToggle).not.toBeNull();
    await act(async () => chatToggle!.click());
    expect(host.querySelector('aside[aria-label="Chat"]')).not.toBeNull();
    expect(host.querySelector('.app[data-right="1"]')).not.toBeNull();

    await act(async () => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
    });
    expect(host.querySelector('aside[aria-label="Chat"]')).toBeNull();

    await act(async () => host.querySelector<HTMLButtonElement>(".ask-agent")!.click());
    expect(host.querySelector('aside[aria-label="Chat"]')).not.toBeNull();
    expect(host.querySelector<HTMLTextAreaElement>('aside[aria-label="Chat"] textarea')?.value).toBe("Summarize my notes");

    // 3. openScreen navigates to another contributed screen.
    await act(async () => host.querySelector<HTMLButtonElement>(".go-archive")!.click());
    expect(host.querySelector(".archive-screen")?.textContent).toBe("Archived notes");

    // 4. Product `chat: false` hides the titlebar toggle and ignores openChat; Safe Mode still keeps threads/chat.
    const noChatProduct: Product = { ...notesProduct, chat: false };
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[noChatProduct]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    expect(host.querySelector('.titlebar button[aria-label="Chat"]')).toBeNull();
    expect(host.querySelector('aside[aria-label="Chat"]')).toBeNull();

    await act(async () => {
      root.render(
        <Frame
          bridge={bridge}
          products={[noChatProduct]}
          state={snap}
          receivedAt={NOW * 1000}
          menu={{ current: () => {} }}
          onState={() => {}}
          safeMode={true}
        />,
      );
    });
    expect(host.querySelector('[data-workspace="threads"]')).not.toBeNull();
  });

  it("gates Escape on visible chat, isolates late /btw replies, resolves openChat against latest selection, clears cites on newThread, and recovers failed followSession", async () => {
    let resolveAside: ((v: { kind: "aside"; answer: string }) => void) | null = null;
    const abortTurn = vi.fn(async () => {});
    const answerAsk = vi.fn(async () => {});
    const followSession = vi.fn(async (id: string) => {
      if (id === "s-bad") throw new Error("session unavailable");
    });
    const sendMessage = vi.fn(async (_session: string, _text: string, mode: string) => {
      if (mode === "aside") {
        return await new Promise<{ kind: "aside"; answer: string }>((resolve) => {
          resolveAside = resolve;
        });
      }
      return { kind: "sent" as const };
    });

    const bridge: Bridge = {
      ...createMockBridge(),
      abortTurn,
      answerAsk,
      followSession,
      sendMessage: sendMessage as Bridge["sendMessage"],
    };

    const tA = thread({ session: "s-a", title: "Thread A" });
    const tB = thread({ session: "s-b", title: "Thread B" });
    const tBad = thread({ session: "s-bad", title: "Broken Thread" });
    const makeSnap = (followedId: string, opts?: { running?: boolean; ask?: boolean }) =>
      state({
        threads: [tA, tB, tBad],
        followed: makeView([], {
          session: followedId,
          turn: opts?.running ? { id: "t1", elapsed_ms: 1000, partial: null } : null,
          asks: opts?.ask
            ? [{ ask_id: "ask-1", call_id: "c1", tool: "bash", request: { kind: "approval", text: "Proceed?", tool: "bash", provider: null, arguments: "{}" } }]
            : [],
        }),
      });

    let liveApi: import("../shell/regions").ShellApi | null = null;
    const prod: Product = {
      id: "edge",
      name: "Edge",
      screens: [
        {
          id: "home",
          title: "Home",
          component: ({ api }) => {
            liveApi = api;
            return <div className="edge-home">Home</div>;
          },
        },
      ],
    };

    await act(async () => {
      root.render(
        <Frame
          bridge={bridge}
          products={[prod]}
          state={makeSnap("s-a", { running: true, ask: true })}
          receivedAt={NOW * 1000}
          menu={{ current: () => {} }}
          onState={() => {}}
        />,
      );
    });

    // Open chat, select Thread A, close chat, then press Escape -> must NOT abort or answerAsk while closed.
    await act(async () => host.querySelector<HTMLButtonElement>('.titlebar button[aria-label="Chat"]')!.click());
    const select = host.querySelector<HTMLSelectElement>('aside[aria-label="Chat"] select')!;
    await act(async () => {
      select.value = "s-a";
      select.dispatchEvent(new Event("change", { bubbles: true }));
    });
    await act(async () => host.querySelector<HTMLButtonElement>('button[aria-label="Close chat"]')!.click());
    expect(host.querySelector('aside[aria-label="Chat"]')).toBeNull();

    await act(async () => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
    });
    expect(abortTurn).not.toHaveBeenCalled();
    expect(answerAsk).not.toHaveBeenCalled();

    // Reopen chat on Thread A (idle), send /btw, switch to Thread B before reply arrives -> reply must NOT appear in B.
    await act(async () => {
      root.render(
        <Frame
          bridge={bridge}
          products={[prod]}
          state={makeSnap("s-a")}
          receivedAt={NOW * 1000}
          menu={{ current: () => {} }}
          onState={() => {}}
        />,
      );
    });
    await act(async () => host.querySelector<HTMLButtonElement>('.titlebar button[aria-label="Chat"]')!.click());
    const area = host.querySelector<HTMLTextAreaElement>('aside[aria-label="Chat"] textarea')!;
    const setVal = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      setVal.call(area, "/btw quick question");
      area.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => {
      area.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
    expect(resolveAside).not.toBeNull();

    // Capture a delayed toast callback from Thread A, switch to Thread B, and resolve /btw + delayed openChat.
    const delayedApi = liveApi!;
    await act(async () => {
      const sel = host.querySelector<HTMLSelectElement>('aside[aria-label="Chat"] select')!;
      sel.value = "s-b";
      sel.dispatchEvent(new Event("change", { bubbles: true }));
    });
    await act(async () => {
      root.render(
        <Frame
          bridge={bridge}
          products={[prod]}
          state={makeSnap("s-b")}
          receivedAt={NOW * 1000}
          menu={{ current: () => {} }}
          onState={() => {}}
        />,
      );
    });
    await act(async () => {
      resolveAside!({ kind: "aside", answer: "Answer meant for Thread A" });
      await Promise.resolve();
    });
    expect(host.textContent).not.toContain("Answer meant for Thread A");

    // Delayed openChat({ prompt }) must target active Thread B (not stale A) and preserve existing draft.
    await act(async () => {
      delayedApi.openChat({ prompt: "Prompt for B" });
    });
    expect(host.querySelector<HTMLTextAreaElement>('aside[aria-label="Chat"] textarea')!.value).toBe("Prompt for B");
    await act(async () => {
      delayedApi.openChat({ prompt: "Should not overwrite" });
    });
    expect(host.querySelector<HTMLTextAreaElement>('aside[aria-label="Chat"] textarea')!.value).toBe("Prompt for B");

    // openChat({ newThread: true, prompt }) clears prior citations on NEW.
    await act(async () => {
      liveApi!.openChat({ newThread: true });
    });
    await act(async () => {
      liveApi!.cite({ ref: "file:a.ts", text: "code" });
    });
    expect(liveApi!.cited.has("file:a.ts")).toBe(true);
    await act(async () => {
      liveApi!.openChat({ newThread: true, prompt: "Fresh start" });
    });
    expect(liveApi!.cited.size).toBe(0);

    // Failed followSession surfaces error + Retry button instead of stuck loading gate.
    await act(async () => {
      const sel = host.querySelector<HTMLSelectElement>('aside[aria-label="Chat"] select')!;
      sel.value = "s-bad";
      sel.dispatchEvent(new Event("change", { bubbles: true }));
    });
    await act(async () => {
      await Promise.resolve();
    });
    expect(host.querySelector('aside[aria-label="Chat"]')?.textContent).toContain("session unavailable");
    expect(host.querySelector('aside[aria-label="Chat"]')?.textContent).toContain("Try again");
  });

  it("shares one changes.wait loop across subscribers, navigates per-tab {screen, params} stacks with Back, and renders ui block fallbacks", async () => {
    // 1. Shared ChangesClient: 2 subscribers + ensureCursor share 1 snapshot & 1 long-poll, route topics, and discard stale reset replies.
    let waitCalls = 0;
    let snapshotState = { boot: "b1", revs: { "app.notes": 1, "app.tasks": 1 } };
    const resolvers: Array<(res: Record<string, unknown>) => void> = [];
    const invoke = vi.fn(async (op: string, params?: Record<string, unknown>) => {
      expect(op).toBe("changes.wait");
      waitCalls++;
      if (!params || !("after" in params)) {
        return { boot: snapshotState.boot, revs: { ...snapshotState.revs }, changed: false };
      }
      return await new Promise<Record<string, unknown>>((resolve) => {
        resolvers.push(resolve);
      });
    });

    const changes = createChangesClient(invoke, { initialRetryMs: 10, maxRetryMs: 20 });
    const noteEvents: string[][] = [];
    const taskEvents: string[][] = [];
    const unsubNotes = changes.subscribe(["app.notes"], (ev) => noteEvents.push([...ev.changedTopics]));
    const unsubTasks = changes.subscribe(["app.tasks"], (ev) => taskEvents.push([...ev.changedTopics]));

    const [c1, c2] = await Promise.all([changes.ensureCursor(), changes.ensureCursor()]);
    expect(c1).toEqual({ boot: "b1", revs: { "app.notes": 1, "app.tasks": 1 } });
    expect(c2).toEqual(c1);
    await vi.waitFor(() => expect(resolvers).toHaveLength(1));
    expect(waitCalls).toBe(2); // 1 initial snapshot + 1 shared long-poll

    // Topic-targeted delivery: only app.notes fires.
    snapshotState = { boot: "b1", revs: { "app.notes": 2, "app.tasks": 1 } };
    resolvers.shift()!({ boot: "b1", revs: { "app.notes": 2, "app.tasks": 1 }, changed: true });
    await vi.waitFor(() => expect(noteEvents).toEqual([["app.notes"]]));
    expect(taskEvents).toEqual([]);

    // Reset discards stale in-flight poll and does not spuriously fire when boot/revs are unchanged.
    await vi.waitFor(() => expect(resolvers).toHaveLength(1));
    const staleResolve = resolvers.shift()!;
    changes.reset();
    staleResolve({ boot: "b1", revs: { "app.notes": 99, "app.tasks": 99 }, changed: true });
    await vi.waitFor(() => expect(resolvers).toHaveLength(1));
    expect(noteEvents).toHaveLength(1);
    expect(taskEvents).toHaveLength(0);

    // Offline topic bump across setActive(false) -> setActive(true) catches up existing subscribers.
    resolvers.shift();
    changes.setActive(false);
    snapshotState = { boot: "b1", revs: { "app.notes": 3, "app.tasks": 1 } };
    changes.setActive(true);
    await vi.waitFor(() => expect(noteEvents).toHaveLength(2));
    expect(taskEvents).toHaveLength(0);

    // Boot change notifies all subscribers.
    await vi.waitFor(() => expect(resolvers).toHaveLength(1));
    resolvers.shift()!({ boot: "b2", revs: { "app.notes": 1, "app.tasks": 1 }, changed: true });
    await vi.waitFor(() => expect(taskEvents).toHaveLength(1));
    expect(noteEvents).toHaveLength(3);
    unsubNotes();
    unsubTasks();
    changes.dispose();

    // Calling subscribe/ensureCursor while inactive or cancelling a pending first snapshot triggers catch-up on resume.
    const inactiveEvents: boolean[] = [];
    const inactiveChanges = createChangesClient(
      async (_op, params) => {
        if (!params || !("after" in params)) return { boot: "c1", revs: { "helyx.product": 2 } };
        return await new Promise(() => {});
      },
      { active: false },
    );
    const offInactive = inactiveChanges.subscribe(["helyx.product"], (ev) => inactiveEvents.push(ev.bootChanged));
    expect(await inactiveChanges.ensureCursor()).toBeNull();
    inactiveChanges.setActive(true);
    await vi.waitFor(() => expect(inactiveEvents).toEqual([true]));
    offInactive();
    inactiveChanges.dispose();

    // Resetting while the very first snapshot is still in flight still notifies subscribers on the resumed snapshot,
    // and a subscriber joining during snapshot backoff also receives catch-up on retry.
    let firstSnapCalls = 0;
    const interruptedEvents: boolean[] = [];
    const backoffEvents: boolean[] = [];
    let failNextSnap = false;
    const interruptedChanges = createChangesClient(
      async (_op, params) => {
        if (!params || !("after" in params)) {
          firstSnapCalls++;
          if (firstSnapCalls === 1) return await new Promise(() => {});
          if (failNextSnap) {
            failNextSnap = false;
            throw new Error("transient snap error");
          }
          return { boot: "d1", revs: { "app.notes": 2 } };
        }
        return await new Promise(() => {});
      },
      { initialRetryMs: 15, maxRetryMs: 20 },
    );
    const offInterrupted = interruptedChanges.subscribe(["app.notes"], (ev) => interruptedEvents.push(ev.bootChanged));
    const pendingCursor = interruptedChanges.ensureCursor();
    interruptedChanges.reset();
    expect(await pendingCursor).toBeNull();
    await vi.waitFor(() => expect(interruptedEvents).toEqual([true]));

    // Synced subscriber preserves baseline across failed reconnect snapshot & offline ensureCursor (no spurious refresh),
    // while a new subscriber joining during reconnect snapshot + reset or during snapshot backoff still catches up.
    failNextSnap = true;
    interruptedChanges.setActive(false);
    expect(await interruptedChanges.ensureCursor()).toBeNull();
    interruptedChanges.setActive(true);
    // Join while the failed reconnect snapshot is backing off -> must still catch up when retry succeeds.
    await new Promise((r) => setTimeout(r, 5));
    const offBackoff = interruptedChanges.subscribe(["app.notes"], (ev) => backoffEvents.push(ev.bootChanged));
    await vi.waitFor(() => expect(backoffEvents).toEqual([true]));
    // Synced subscriber saw unchanged { boot: "d1", revs: { "app.notes": 2 } } -> no spurious second event!
    expect(interruptedEvents).toEqual([true]);

    // Joining during an in-flight reconnect snapshot that gets reset before completion still catches up.
    let holdSnap = true;
    const midReconnectEvents: boolean[] = [];
    const midChanges = createChangesClient(async (_op, params) => {
      if (!params || !("after" in params)) {
        if (holdSnap) return await new Promise(() => {});
        return { boot: "m1", revs: { "app.notes": 1 } };
      }
      return await new Promise(() => {});
    });
    holdSnap = false;
    const offSynced = midChanges.subscribe(["app.notes"], () => {});
    await midChanges.ensureCursor();
    holdSnap = true;
    midChanges.reset();
    const offMid = midChanges.subscribe(["app.notes"], (ev) => midReconnectEvents.push(ev.bootChanged));
    holdSnap = false;
    midChanges.reset();
    await vi.waitFor(() => expect(midReconnectEvents).toEqual([true]));
    offMid();
    offSynced();
    midChanges.dispose();

    // Synced subscriber still catches up after an unsupported intermediate reconnect.
    let unsupPhase: "first" | "unsupported" | "supported" = "first";
    const unsupReconnectEvents: boolean[] = [];
    const unsupReconnect = createChangesClient(async (_op, params) => {
      if (unsupPhase === "unsupported") throw new InvokeError("unknown_op", "unknown operation");
      if (!params || !("after" in params)) {
        return unsupPhase === "first"
          ? { boot: "u1", revs: { "app.notes": 1 } }
          : { boot: "u2", revs: { "app.notes": 3 } };
      }
      return await new Promise(() => {});
    });
    const offUnsup = unsupReconnect.subscribe(["app.notes"], (ev) => unsupReconnectEvents.push(ev.bootChanged));
    expect(await unsupReconnect.ensureCursor()).toEqual({ boot: "u1", revs: { "app.notes": 1 } });
    unsupPhase = "unsupported";
    unsupReconnect.reset();
    expect(await unsupReconnect.ensureCursor()).toBeNull();
    unsupPhase = "supported";
    unsupReconnect.reset();
    await vi.waitFor(() => expect(unsupReconnectEvents).toEqual([true]));
    offUnsup();
    unsupReconnect.dispose();

    offBackoff();
    offInterrupted();
    interruptedChanges.dispose();

    // Unsupported server stops cleanly without retrying.
    const unsupportedInvoke = vi.fn(async () => {
      throw new InvokeError("unknown_op", "unknown operation");
    });
    const unsupportedChanges = createChangesClient(unsupportedInvoke, { initialRetryMs: 5, maxRetryMs: 10 });
    unsupportedChanges.subscribe(["helyx.product"], () => {});
    expect(await unsupportedChanges.ensureCursor()).toBeNull();
    expect(unsupportedInvoke).toHaveBeenCalledTimes(1);
    unsupportedChanges.dispose();

    // 2. Desktop per-tab {screen, params} stack, route-keyed state & ErrorGuard reset, hot-reload persistence, hidden-only empty canvas, and shared api.subscribeChanges.
    const bridge = createMockBridge();
    const snap = state();
    const changesEvents: string[][] = [];
    let detailDraftState = 0;
    const prod: Product = {
      id: "notes",
      name: "Notes",
      screens: [
        {
          id: "list",
          title: "Notes",
          component: ({ api }) => {
            useEffect(() => api.subscribeChanges(["app.notes"], (ev) => changesEvents.push([...ev.changedTopics])), [api]);
            return (
              <div className="list-screen">
                <button type="button" className="open-detail" onClick={() => api.openScreen("detail", { id: "n42" })}>
                  Open 42
                </button>
              </div>
            );
          },
        },
        {
          id: "detail",
          title: "Note Detail",
          hidden: true,
          component: ({ api }) => {
            const id = String(api.route?.params?.id ?? "");
            if (id === "bad") throw new Error("detail boom");
            const [draft, setDraft] = useState(() => `draft-${id}`);
            detailDraftState = draft.length;
            return (
              <div className="detail-screen">
                detail:{id}|draft:{draft}|back:{String(api.canGoBack)}
                <button type="button" className="edit-draft" onClick={() => setDraft("edited")}>
                  Edit
                </button>
                <button type="button" className="open-43" onClick={() => api.openScreen("detail", { id: "n43" })}>
                  Open 43
                </button>
                <button type="button" className="open-bad" onClick={() => api.openScreen("detail", { id: "bad" })}>
                  Open Bad
                </button>
              </div>
            );
          },
        },
        {
          id: "archive",
          title: "Archive",
          component: () => <div className="archive-screen">Archive</div>,
        },
      ],
    };

    let sharedWait: ((r: Record<string, unknown>) => void) | null = null;
    const sharedChanges = createChangesClient(async (_op, params) => {
      if (!params || !("after" in params)) return { boot: "d1", revs: { "app.notes": 1 } };
      return await new Promise<Record<string, unknown>>((resolve) => {
        sharedWait = resolve;
      });
    });

    await act(async () => {
      root.render(
        <Frame
          bridge={bridge}
          changes={sharedChanges}
          products={[prod]}
          state={snap}
          receivedAt={NOW * 1000}
          menu={{ current: () => {} }}
          onState={() => {}}
        />,
      );
    });

    // api.subscribeChanges shares the shell's ChangesClient loop.
    await vi.waitFor(() => expect(sharedWait).not.toBeNull());
    sharedWait!({ boot: "d1", revs: { "app.notes": 2 } });
    await vi.waitFor(() => expect(changesEvents).toEqual([["app.notes"]]));
    sharedChanges.dispose();

    // Hidden screen is omitted from sidebar navigation.
    const navButtons = Array.from(host.querySelectorAll(".sb-nav button")).map((b) => b.textContent);
    expect(navButtons.some((t) => t?.includes("Note Detail"))).toBe(false);
    expect(host.querySelector('.titlebar button[aria-label="Back"]')).toBeNull();

    // Open hidden detail screen with params -> Titlebar Back appears and params flow into api.route.
    await act(async () => host.querySelector<HTMLButtonElement>(".open-detail")!.click());
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n42|draft:draft-n42|back:true");
    await act(async () => host.querySelector<HTMLButtonElement>(".edit-draft")!.click());
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n42|draft:edited|back:true");
    expect(detailDraftState).toBe("edited".length);

    // Navigating to detail{id:"n43"} remounts component state (never leaks entity n42's draft).
    await act(async () => host.querySelector<HTMLButtonElement>(".open-43")!.click());
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n43|draft:draft-n43|back:true");

    // Navigating to a crashing route and clicking Back recovers cleanly to n43 (Guard remounts).
    const consoleErr = vi.spyOn(console, "error").mockImplementation(() => {});
    await act(async () => host.querySelector<HTMLButtonElement>(".open-bad")!.click());
    expect(host.querySelector(".detail-screen")).toBeNull();
    await act(async () => host.querySelector<HTMLButtonElement>('.titlebar button[aria-label="Back"]')!.click());
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n43|draft:draft-n43|back:true");
    consoleErr.mockRestore();

    // Switch to Archive tab and back to Notes tab -> Notes tab remembers its detail stack.
    const archiveTab = Array.from(host.querySelectorAll<HTMLButtonElement>(".sb-nav button")).find((b) => b.textContent?.includes("Archive"))!;
    const notesTab = Array.from(host.querySelectorAll<HTMLButtonElement>(".sb-nav button")).find((b) => b.textContent?.includes("Notes"))!;
    await act(async () => archiveTab.click());
    expect(host.querySelector(".archive-screen")).not.toBeNull();
    expect(host.querySelector('.titlebar button[aria-label="Back"]')).toBeNull();

    await act(async () => notesTab.click());
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n43|draft:draft-n43|back:true");

    // Transient empty-product reconnect gap preserves active tab and back stack when bundle returns.
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[prod]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n43|draft:draft-n43|back:true");

    // Hot-reload removing detail screen persists reconciled nav so restoring detail later stays on root.
    const prodWithoutDetail: Product = { ...prod, screens: prod.screens!.filter((s) => s.id !== "detail") };
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[prodWithoutDetail]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    expect(host.querySelector(".list-screen")).not.toBeNull();
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[prod]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    expect(host.querySelector(".list-screen")).not.toBeNull();
    expect(host.querySelector('.titlebar button[aria-label="Back"]')).toBeNull();

    // A loaded product that intentionally removes ALL screens still reconciles and drops old detail routes.
    await act(async () => host.querySelector<HTMLButtonElement>(".open-detail")!.click());
    expect(host.querySelector(".detail-screen")?.textContent).toContain("detail:n42");
    const prodWithZeroScreens: Product = { ...prod, screens: [] };
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[prodWithZeroScreens]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[prod]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    expect(host.querySelector(".list-screen")).not.toBeNull();
    expect(host.querySelector(".detail-screen")).toBeNull();

    // Hidden-only product shows empty canvas instead of a route-less detail screen.
    const hiddenOnly: Product = { ...prod, screens: prod.screens!.filter((s) => s.hidden) };
    await act(async () => {
      root.render(
        <Frame bridge={bridge} products={[hiddenOnly]} state={snap} receivedAt={NOW * 1000} menu={{ current: () => {} }} onState={() => {}} />,
      );
    });
    expect(host.querySelector(".detail-screen")).toBeNull();
    expect(host.textContent).toContain("Your app is ready");

    // 3. Forward-compatible Desktop UiBlockView fallback for kind: "ui" (including future schema versions).
    await act(async () => {
      root.render(
        <div>
          <UiBlockView block={{ kind: "ui", version: 99, text: "Revenue: $42k", block: { type: "future_widget" } }} />
          <UiBlockView block={{ kind: "ui", version: 99, text: "", block: { type: "future_widget", title: "Q4 Report" } }} />
        </div>,
      );
    });
    expect(host.textContent).toContain("Revenue: $42k");
    expect(host.textContent).toContain("Q4 Report");
  });
});
