// @vitest-environment happy-dom
// Shell state subscription retry when `bridge.onState` fails on startup.

import { StrictMode, act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { FakeTunnel, type JsonObject } from "../../../shared/wire";
import { App } from "../App";
import * as bridgeMod from "../lib/bridge";
import { createWireBridge, type Bridge, type HostAdapter } from "../lib/bridge";
import { BUILTIN_SLASH_COMMANDS } from "../lib/commands";
import { createMockBridge } from "../lib/mock";
import type { DesktopState } from "../lib/types";
import { Composer } from "../shell/Composer";
import type { Product } from "../shell/regions";
import { Shell } from "../shell/Shell";
import { state, thread } from "./fixtures";

const threadProduct: Product = { id: "threads_test", name: "Threads Test", workspace: "threads" };

const folderProduct: Product = {
  id: "folder_test",
  name: "Folder Test",
  workspace: "threads",
  contextStrip: [
    {
      key: "project",
      kind: "pick",
      label: "Project",
      options: (ctx) => [...ctx.state.projects.map((p) => ({ value: p.id, label: p.name })), { value: "", label: "None" }],
      initial: (ctx) => ctx.state.initial_project ?? ctx.state.projects[0]?.id ?? "",
      apply: (values, request, ctx) => {
        const folder = ctx.state.folders[values.project];
        return folder ? { ...request, cwd: folder } : request;
      },
    },
  ],
};

describe("Shell onState subscription", () => {
  let host: HTMLDivElement;
  let root: Root;
  const tick = (ms: number) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
  const unmount = () => act(async () => root.unmount());
  const mount = (over: Partial<Bridge>, products: Product[] = [threadProduct]) => act(async () => { root.render(<Shell bridge={{ ...createMockBridge(), ...over }} products={products} />); });

  beforeEach(() => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    vi.useFakeTimers();
    document.body.append((host = document.createElement("div")));
    root = createRoot(host);
  });
  afterEach(async () => { await unmount(); host.remove(); vi.useRealTimers(); });

  it("retries onState after a rejection, refreshes snapshot, and receives subsequent updates", async () => {
    let listener: ((s: DesktopState) => void) | null = null;
    const unlisten = vi.fn();
    const snap = (title: string) => state({ threads: [thread({ session: "s1", title })] });
    const getSnapshot = vi.fn<Bridge["getSnapshot"]>().mockResolvedValueOnce(snap("Initial thread")).mockResolvedValueOnce(snap("Refreshed thread"));
    const onState = vi.fn<Bridge["onState"]>().mockRejectedValueOnce(new Error("listen failed")).mockImplementationOnce(async (h) => { listener = h; return unlisten; });

    await mount({ getSnapshot, onState });
    expect([onState.mock.calls.length, host.textContent]).toEqual([1, expect.stringContaining("Initial thread")]);
    await tick(1_000);
    expect([onState.mock.calls.length, getSnapshot.mock.calls.length, listener, host.textContent]).toEqual([2, 2, expect.any(Function), expect.stringContaining("Refreshed thread")]);
    await act(async () => { listener!(snap("Live update")); });
    expect(host.textContent).toContain("Live update");
    await unmount();
    expect(unlisten).toHaveBeenCalledTimes(1);
  });

  it.each([
    { name: "cancels a pending retry timer on unmount", unmountFirst: true, advanceMs: 2_000, expectedCalls: 1 },
    { name: "stops retrying after persistent onState rejections", unmountFirst: false, advanceMs: 20_000, expectedCalls: 6 },
  ])("$name", async ({ unmountFirst, advanceMs, expectedCalls }) => {
    const onState = vi.fn<Bridge["onState"]>().mockRejectedValue(new Error("listen failed"));
    await mount({ getSnapshot: vi.fn<Bridge["getSnapshot"]>().mockResolvedValue(state()), onState });
    if (unmountFirst) { expect(onState).toHaveBeenCalledTimes(1); await unmount(); }
    await tick(advanceMs);
    expect(onState).toHaveBeenCalledTimes(expectedCalls);
  });

  it("handles slash popover Escape, Shift+Tab, Tab, and exact-name Enter without leaking Escape to window", async () => {
    const onSubmit = vi.fn();
    const windowKeys: string[] = [];
    const onWindowKey = (e: globalThis.KeyboardEvent) => windowKeys.push(`${e.shiftKey ? "Shift+" : ""}${e.key}`);
    window.addEventListener("keydown", onWindowKey);

    function Harness({ initial }: { initial: string }) {
      const [draft, setDraft] = useState(initial);
      return (
        <Composer
          draft={draft}
          setDraft={setDraft}
          cites={[]}
          onCite={() => {}}
          onUncite={() => {}}
          stashed={false}
          placeholder="Ask"
          running={true}
          disabled={false}
          hero={false}
          sendKey="enter"
          model={null}
          effort={null}
          catalog={[]}
          providers={[]}
          memory={{ pinned: [] }}
          pickerOpen={false}
          setPickerOpen={() => {}}
          onModel={() => {}}
          onEffort={() => {}}
          onPin={() => {}}
          onProviders={() => {}}
          onAttach={() => {}}
          onSubmit={onSubmit}
          onStop={() => {}}
          queued={0}
          elevated={[]}
          onSaveLargePaste={async () => ""}
          commands={BUILTIN_SLASH_COMMANDS}
        />
      );
    }

    try {
      await act(async () => { root.render(<Harness initial="/h" />); });
      const area = host.querySelector("textarea")!;
      expect(host.querySelector('[role="listbox"]')).not.toBeNull();

      // Shift+Tab must NOT pick a slash command and MUST still bubble for mode cycling.
      await act(async () => { area.dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", shiftKey: true, bubbles: true, cancelable: true })); });
      expect(area.value).toBe("/h");
      expect(windowKeys).toContain("Shift+Tab");

      // Escape dismisses the popover and stops propagation so a running turn is not aborted.
      windowKeys.length = 0;
      await act(async () => { area.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true })); });
      expect(host.querySelector('[role="listbox"]')).toBeNull();
      expect(windowKeys).toEqual([]);

      // Exact command name + Enter submits directly instead of requiring Enter twice.
      await act(async () => { root.render(<Harness key="exact" initial="/handoff" />); });
      const exactArea = host.querySelector("textarea")!;
      await act(async () => { exactArea.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true })); });
      expect(onSubmit).toHaveBeenCalledWith("/handoff", false);
    } finally {
      window.removeEventListener("keydown", onWindowKey);
    }
  });

  it("creates only one bridge per webview when App mounts under React StrictMode", async () => {
    const spy = vi.spyOn(bridgeMod, "createBridge").mockReturnValue(createMockBridge());
    try {
      await act(async () => {
        root.render(
          <StrictMode>
            <App />
          </StrictMode>,
        );
      });
      expect(spy).toHaveBeenCalledTimes(1);
    } finally {
      spy.mockRestore();
    }
  });

  it("does not send local folder paths to a paired server via commands.list when host metadata arrives late", async () => {
    const tunnel = new FakeTunnel();
    const sentCommands: { epoch: number; op: string; params: JsonObject }[] = [];
    tunnel.onSend = (epoch, frames) => {
      const out: JsonObject[] = [];
      for (const raw of frames) {
        const req = JSON.parse(raw) as { type: string; id?: string; op?: string; params?: JsonObject };
        if (req.type !== "req" || !req.id || !req.op) continue;
        sentCommands.push({ epoch, op: req.op, params: req.params ?? {} });
        if (req.op === "records.subscribe") out.push({ type: "res", id: req.id, ok: true, result: { records: [], more: false } });
        else if (req.op === "providers.list") out.push({ type: "res", id: req.id, ok: true, result: { providers: [] } });
        else if (req.op === "sessions.saved") out.push({ type: "res", id: req.id, ok: true, result: { items: [], next: null } });
        else if (req.op === "worktrees.list") out.push({ type: "res", id: req.id, ok: true, result: { worktrees: [] } });
        else if (req.op === "commands.list") out.push({ type: "res", id: req.id, ok: true, result: { commands: [] } });
        else out.push({ type: "res", id: req.id, ok: true, result: {} });
      }
      if (out.length > 0) queueMicrotask(() => tunnel.emitFrames(out, epoch));
    };

    const host: HostAdapter = {
      preview: true,
      getHostInfo: async () => ({
        dataDir: "/tmp/helyx",
        initialCwd: "/local/private",
        activeServer: { kind: "local" },
        pairedServers: [{ name: "vps", address: "100.64.0.2:4443" }],
      }),
      onMenu: async () => () => {},
      connectPair: async () => ({ name: "vps", address: "100.64.0.2:4443" }),
      selectServer: async () => {},
      removePairedServer: async () => {},
      saveLargePaste: async () => "/tmp/p",
      openInFinder: async () => {},
      pickFolder: async () => null,
      pickFiles: async () => [],
    };
    const bridge = createWireBridge(tunnel, host);
    // Remote tunnel connects BEFORE host metadata updates away from `{ kind: "local" }`.
    tunnel.connect(["coding"], "100.64.0.2:4443");

    await act(async () => {
      root.render(<Shell bridge={bridge} products={[folderProduct]} />);
    });
    await tick(100);

    const leaked = sentCommands.filter(
      (c) => (c.op === "commands.list" || c.op === "worktrees.list") && c.params.cwd === "/local/private",
    );
    expect(leaked).toEqual([]);
  });

  it("preserves the local initial project folder when switching paired -> local before the old remote tunnel stops", async () => {
    const tunnel = new FakeTunnel();
    const starts: JsonObject[] = [];
    tunnel.onSend = (epoch, frames) => {
      const out: JsonObject[] = [];
      for (const raw of frames) {
        const req = JSON.parse(raw) as { type: string; id?: string; op?: string; params?: JsonObject };
        if (req.type !== "req" || !req.id || !req.op) continue;
        if (req.op === "records.subscribe") out.push({ type: "res", id: req.id, ok: true, result: { records: [], more: false } });
        else if (req.op === "providers.list") {
          out.push({
            type: "res",
            id: req.id,
            ok: true,
            result: { providers: [{ id: "kestrel", kind: "api", available: true, models: ["large-4"] }] },
          });
        } else if (req.op === "sessions.saved") out.push({ type: "res", id: req.id, ok: true, result: { items: [], next: null } });
        else if (req.op === "worktrees.list") out.push({ type: "res", id: req.id, ok: true, result: { worktrees: [] } });
        else if (req.op === "commands.list") out.push({ type: "res", id: req.id, ok: true, result: { commands: [] } });
        else if (req.op === "start") {
          starts.push(req.params ?? {});
          out.push({ type: "res", id: req.id, ok: true, result: { session: "s-local" } });
        } else out.push({ type: "res", id: req.id, ok: true, result: {} });
      }
      if (out.length > 0) queueMicrotask(() => tunnel.emitFrames(out, epoch));
    };

    let hostListener: ((info: bridgeMod.HostInfo) => void) | null = null;
    const emitHost = (info: bridgeMod.HostInfo) => hostListener?.(info);
    let activeServer: bridgeMod.HostInfo["activeServer"] = { kind: "paired", name: "vps", address: "100.64.0.2:4443" };
    const currentHost = (): bridgeMod.HostInfo => ({
      dataDir: "/tmp/helyx",
      initialCwd: "/local/project",
      activeServer,
      pairedServers: [{ name: "vps", address: "100.64.0.2:4443" }],
    });

    const hostAdapter: HostAdapter = {
      preview: true,
      getHostInfo: async () => currentHost(),
      onHostInfo: (cb) => {
        hostListener = cb;
        return () => {
          hostListener = null;
        };
      },
      onMenu: async () => () => {},
      connectPair: async () => ({ name: "vps", address: "100.64.0.2:4443" }),
      selectServer: async () => {},
      removePairedServer: async () => {},
      saveLargePaste: async () => "/tmp/p",
      openInFinder: async () => {},
      pickFolder: async () => null,
      pickFiles: async () => [],
    };
    const bridge = createWireBridge(tunnel, hostAdapter, currentHost());
    tunnel.connect(["coding"], "100.64.0.2:4443");

    await act(async () => {
      root.render(<Shell bridge={bridge} products={[folderProduct]} />);
    });
    await tick(50);

    // Host publishes Local BEFORE the old remote tunnel stops (matching Desktop::switch order).
    activeServer = { kind: "local" };
    await act(async () => {
      emitHost(currentHost());
    });
    // Now the old remote tunnel stops (`starting` on epoch 2) and Local connects.
    await act(async () => {
      tunnel.emitStatus({ kind: "starting" }, tunnel.epoch + 1);
      tunnel.emitStatus({ kind: "connected", extensions: ["coding"], remote: null }, tunnel.epoch);
    });
    await tick(50);

    // Submitting a prompt in the Local New Thread stage must include the initial local folder.
    const area = host.querySelector("textarea")!;
    const setNativeValue = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      setNativeValue.call(area, "Hello local");
      area.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => {
      area.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    });
    await tick(50);

    expect(starts).toHaveLength(1);
    expect(starts[0].cwd).toBe("/local/project");
  });

  it("propagates WireClient subscribe refusals to Shell's retry UI and recovers on Try again", async () => {
    const tunnel = new FakeTunnel();
    let subscribeCalls = 0;
    tunnel.onSend = (epoch, frames) => {
      const out: JsonObject[] = [];
      for (const raw of frames) {
        const req = JSON.parse(raw) as { type: string; id?: string; op?: string; params?: JsonObject };
        if (req.type !== "req" || !req.id || !req.op) continue;
        if (req.op === "records.subscribe") {
          out.push({
            type: "res",
            id: req.id,
            ok: true,
            result: {
              records: [
                {
                  session: "s-flaky",
                  project: null,
                  title: "Flaky thread",
                  labels: [],
                  archived: false,
                  created_at: 1_800_000_000,
                  updated_at: 1_800_000_000,
                  cwd: null,
                  model: "kestrel/large-4",
                  prompt: "Flaky thread",
                  active_at: 1_800_000_000,
                  parent: null,
                  status: "idle",
                  pinned: false,
                  snoozed_until: null,
                  settled_at: null,
                  archived_at: null,
                  last_read_seq: 0,
                  inbox: "active",
                  unread: false,
                },
              ],
              more: false,
            },
          });
        } else if (req.op === "providers.list") {
          out.push({ type: "res", id: req.id, ok: true, result: { providers: [] } });
        } else if (req.op === "sessions.saved") {
          out.push({ type: "res", id: req.id, ok: true, result: { items: [], next: null } });
        } else if (req.op === "subscribe") {
          subscribeCalls += 1;
          if (subscribeCalls === 1 || subscribeCalls === 3) {
            out.push({ type: "res", id: req.id, ok: false, error: { code: "session_not_found", text: "session gone" } });
          } else {
            out.push({
              type: "res",
              id: req.id,
              ok: true,
              result: {
                sub: `sub-${subscribeCalls}`,
                snapshot: {
                  instance_id: "inst-1",
                  seq: 1,
                  messages: [{ id: "u1", role: "user", content: [{ type: "text", text: "Recovered message" }] }],
                  older: 0,
                  turn: null,
                  model: "kestrel/large-4",
                  permission_mode: "supervised",
                  interaction_mode: "default",
                  queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
                  persisting: true,
                  asks: [],
                  activated: [],
                  usage: { input: 0, output: 0, cache_read: 0, cache_write: 0, cost: 0, unknown: false, list: false },
                  context: { tokens: 100, window: 200_000, model: "kestrel/large-4", bytes: 0 },
                },
              },
            });
          }
        } else {
          out.push({ type: "res", id: req.id, ok: true, result: {} });
        }
      }
      if (out.length > 0) queueMicrotask(() => tunnel.emitFrames(out, epoch));
    };

    const hostAdapter: HostAdapter = {
      preview: true,
      getHostInfo: async () => ({ dataDir: "/tmp/helyx", initialCwd: null, activeServer: { kind: "local" }, pairedServers: [] }),
      onMenu: async () => () => {},
      connectPair: async () => ({ name: "vps", address: "100.64.0.2:4443" }),
      selectServer: async () => {},
      removePairedServer: async () => {},
      saveLargePaste: async () => "/tmp/p",
      openInFinder: async () => {},
      pickFolder: async () => null,
      pickFiles: async () => [],
    };
    const bridge = createWireBridge(tunnel, hostAdapter);
    tunnel.connect([], null);

    await act(async () => {
      root.render(<Shell bridge={bridge} products={[threadProduct]} />);
    });
    await tick(50);

    // 1. Initial subscribe refused -> Shell shows error + Retry instead of spinning forever.
    const row = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.includes("Flaky thread"))!;
    await act(async () => row.click());
    await tick(50);
    expect(subscribeCalls).toBe(1);
    expect(host.textContent).toContain("session gone");

    // 2. Try again -> valid snapshot accepted, tunnel stays healthy, and transcript renders.
    const retryBtn = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Try again")!;
    await act(async () => retryBtn.click());
    await tick(50);
    expect(subscribeCalls).toBe(2);
    expect(tunnel.broken).toEqual([]);
    expect(host.textContent).toContain("Recovered message");
    expect(host.textContent).not.toContain("session gone");

    // 3. Reconnect refusal on a previously opened thread (cached view present) still surfaces retry UI.
    await act(async () => {
      tunnel.emitStatus({ kind: "reconnecting" }, tunnel.epoch);
      tunnel.connect([], null);
    });
    await tick(50);
    expect(subscribeCalls).toBe(3);
    expect(tunnel.broken).toEqual([]);
    expect(host.textContent).toContain("session gone");
    expect(host.textContent).toContain("Try again");
  });
});
