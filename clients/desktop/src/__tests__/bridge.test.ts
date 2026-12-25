import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import {
  OP_TIMEOUT_MARGIN_MS, OP_TIMEOUT_MS, createClientMemory, createTauriBridge,
  mapMenuId, mapSnapshot, observeTurn, type RawAppSnapshot, type RawModelInfo,
} from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";
import type { StartRequest } from "../lib/types";

type RawSession = NonNullable<RawAppSnapshot["session"]>;
type RawMessage = RawSession["messages"][number];
type RawProvider = RawAppSnapshot["providers"][number];
type RawRecord = RawAppSnapshot["records"][number];
type RawReply = RawAppSnapshot["replies"][number];

const calls: { command: string; args: Record<string, unknown> | undefined }[] = [];
const eventListeners = new Map<string, Set<(event: { payload: unknown }) => void>>();
let raw: RawAppSnapshot;

const emitEvent = (name: string, payload: unknown) => { for (const cb of eventListeners.get(name) ?? []) cb({ payload }); };
const emitRev = (revision: number, patch: Partial<RawAppSnapshot> = {}) => { raw = { ...raw, revision, ...patch }; emitEvent("helyx:state", revision); };
const last = () => calls[calls.length - 1];
const getInvokeMock = () => vi.mocked(invoke);
type InvokeImpl = NonNullable<ReturnType<ReturnType<typeof getInvokeMock>["getMockImplementation"]>>;
const snapshotCalls = () => getInvokeMock().mock.calls.filter(([cmd]) => cmd === "get_snapshot").length;

vi.mock("@tauri-apps/api/core", () => ({
  invoke: vi.fn(async (command: string, args?: Record<string, unknown>) => {
    if (command === "get_snapshot") return raw;
    calls.push({ command, args });
    const send = calls.length;
    raw.outcomes.push({ send, state: "ok", reason: null });
    return send;
  }),
}));
vi.mock("@tauri-apps/api/event", () => ({
  listen: vi.fn(async (name: string, cb: (event: { payload: unknown }) => void) => {
    const set = eventListeners.get(name) ?? new Set<(event: { payload: unknown }) => void>();
    eventListeners.set(name, set);
    set.add(cb);
    return () => { set.delete(cb); };
  }),
}));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(async () => null) }));

const INBOX = { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, unread: false, state: "active" as const };
const prov = (extra: Partial<RawProvider> = {}): RawProvider => ({ id: "kestrel", harness: true, available: true, models: ["large-4"], ...extra });
const rec = (session: string, extra: Partial<RawRecord> = {}): RawRecord => ({
  session, project: null, title: "", cwd: "/Users/dev/code/helyx", model: "kestrel/large-4", prompt: "", activeAt: 1, status: "idle", inbox: { ...INBOX }, ...extra,
});
const textMsg = (id: string, text: string, role: "user" | "assistant" = "assistant"): RawMessage => ({ id, role, content: [{ type: "text", text }] });
const toolMsg = (cmd: string, text: string, done: boolean): RawMessage => ({
  id: "a1", role: "assistant", content: [{ type: "tool_call", id: "c1", name: "bash", arguments: { cmd } }],
  uiBlocks: [{ kind: "plan", text, steps: [{ text: "a", done }] }],
});
const session = (running: boolean, extra: Partial<RawSession> = {}): RawSession => ({
  id: "s1", model: "kestrel/large-4", running, asks: [], messages: [textMsg("u1", "Hello", "user")],
  partial: null, queue: { steers: 1, followUps: 2 }, usage: { contextTokens: 1000, contextWindow: 200_000 }, ...extra,
});
const snapshot = (partial: Partial<RawAppSnapshot> = {}): RawAppSnapshot => ({
  revision: 1, dataDir: "/tmp/helyx", initialCwd: "/Users/dev/code/helyx", connection: "connected", hasRecords: true, followed: null,
  providers: [prov()],
  records: [
    rec("s1", { title: "Test Thread", prompt: "Hello", activeAt: 1000 }),
    rec("s2", { project: "ledger", cwd: "/Users/dev/code/ledger-api/.worktrees/x", prompt: "Fix it", activeAt: 900, status: "waiting", parent: { session: "s1", kind: "child" }, inbox: { ...INBOX, pinned: true, state: "waiting" } }),
  ],
  live: [], saved: [],
  worktrees: [{ path: "/Users/dev/code/helyx", branch: "main", dirty: 2 }, { path: "/Users/dev/code/ledger-api/.worktrees/x", branch: "wt/x", dirty: 0 }],
  outcomes: [], replies: [], session: null, ...partial,
});
const map = (partial: Partial<RawAppSnapshot> = {}, folders?: string[]) => mapSnapshot(snapshot(partial), createClientMemory(folders));

async function initBridge(partial: Partial<RawAppSnapshot> = {}) {
  calls.length = 0; eventListeners.clear();
  raw = snapshot({ followed: "s1", session: session(false), ...partial });
  const bridge = createTauriBridge();
  await bridge.getSnapshot();
  return bridge;
}
async function withInvoke(override: (orig: InvokeImpl) => InvokeImpl, fn: () => Promise<void>) {
  const mock = getInvokeMock();
  const orig = mock.getMockImplementation()!;
  mock.mockImplementation(override(orig));
  try { await fn(); } finally { mock.mockImplementation(orig); }
}

describe("mapMenuId", () => {
  it("maps native src-tauri menu ids", () => {
    const cases: [string, string | null][] = [
      ["app.settings", "settings"], ["file.new_thread", "new_thread"], ["file.attach", "attach"],
      ["edit.search_threads", "command_palette"],
      ["view.diff_drawer", "diff_drawer"], ["view.terminal", null], ["thread.aside", "side_chat"], ["unknown.item", null],
    ];
    for (const [id, expected] of cases) expect(mapMenuId(id), id).toBe(expected);
  });
});

describe("mapSnapshot", () => {
  it("normalizes raw wire diff ui_blocks with signed string lines in mapSnapshot", () => {
    const state = map({
      session: {
        id: "s1",
        model: "kestrel/large-4",
        running: false,
        asks: [],
        partial: null,
        queue: { steers: 0, followUps: 0 },
        usage: { contextTokens: null, contextWindow: null },
        messages: [
          {
            id: "r1",
            role: "tool_result",
            content: [{ type: "text", text: "ok" }],
            toolCallId: "c1",
            toolName: "edit",
            uiBlocks: [
              {
                kind: "diff",
                text: "--- a/f.ex\n+++ b/f.ex\n@@ -1,1 +1,2 @@\n-old\n+new1\n+new2\n",
                path: "f.ex",
                added: 2,
                removed: 1,
                hunks: [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 2, lines: ["-old", "+new1", "+new2"] }],
              } as unknown as import("../lib/types").UiBlock,
            ],
          },
        ],
      },
    });
    const block = state.followed?.messages[0].ui_blocks?.[0];
    expect(block).toMatchObject({
      kind: "diff",
      path: "f.ex",
      added: 2,
      removed: 1,
      hunks: [
        {
          header: "@@ -1,1 +1,2 @@",
          old_start: 1,
          new_start: 1,
          lines: [
            { kind: "removed", text: "old", old: 1, new: null },
            { kind: "added", text: "new1", old: null, new: 1 },
            { kind: "added", text: "new2", old: null, new: 2 },
          ],
        },
      ],
    });
  });
  it("maps threads, workspace facts, projects, and live/saved fallback", () => {
    const state = map({}, ["/Users/dev/notes"]);
    expect(state.server).toEqual({ kind: "connected", remote: null });
    expect(Object.keys(state.threads[0]).sort()).toEqual(["active_at", "inbox", "model", "parent", "project", "session", "status", "title"]);
    expect(state.threads[0]).toMatchObject({ session: "s1", title: "Test Thread", parent: null, status: "idle" });
    expect(state.threads[1]).toMatchObject({ title: "Fix it", status: "waiting", parent: { session: "s1", kind: "child" }, inbox: { pinned: true, state: "waiting" } });
    expect(state.workspaces.threads.s1).toEqual({ cwd: "/Users/dev/code/helyx", branch: "main", worktree: false, dirty: 2 });
    expect(state.workspaces.threads.s2).toMatchObject({ branch: "wt/x", worktree: true });
    expect([state.workspaces.initial, state.workspaces.projects.ledger.path]).toEqual(["/Users/dev/code/helyx", "/Users/dev/code/ledger-api/.worktrees/x"]);
    expect(state.threads.map((t) => t.project)).toEqual(["/Users/dev/code/helyx", "ledger"]);
    expect(state.projects).toEqual([{ id: "/Users/dev/code/helyx", name: "helyx" }, { id: "/Users/dev/notes", name: "notes" }, { id: "ledger", name: "ledger" }]);

    const fallback = map({
      hasRecords: false, records: [], live: [{ id: "l1", cwd: "/a", model: "m", running: true }, { id: "l2", cwd: null, model: "m", running: false }],
      saved: [{ id: "l1", cwd: "/a", model: "m", mtime: 5, prompt: "dup" }, { id: "v1", cwd: null, model: "m", mtime: 7, prompt: "Saved" }],
    });
    expect(fallback.threads.map((t) => [t.session, t.status, t.title, t.project])).toEqual([
      ["l1", "running", "l1", "/a"],
      ["l2", "idle", "l2", null],
      ["v1", "stopped", "Saved", null],
    ]);
    expect(fallback.workspaces.threads.l2).toBeUndefined();
    expect(fallback.workspaces.threads.v1).toBeUndefined();
  });

  it("maps provider metadata, modelInfo, effortLevels, displayName, and legacy", () => {
    const mi = (over: Partial<RawModelInfo> & { id: string }): RawModelInfo => ({
      displayName: over.id,
      billing: "unknown",
      contextWindow: null,
      effortLevels: [],
      defaultEffort: null,
      legacy: false,
      ...over,
    });
    expect(map().providers[0]).toEqual({ id: "kestrel", name: undefined, harness: true, available: true, models: ["large-4"], model_info: undefined, billing: undefined, limit: undefined });
    const info = mi({ id: "large-4", displayName: "Kestrel Large 4", contextWindow: 400_000, effortLevels: ["Low", "High"] });
    const expected = { "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: ["Low", "High"], legacy: false } };
    const base = { name: "Kestrel", billing: "Subscription", limit: { text: "62%", reached: false } };
    const mapped = map({ providers: [prov({ ...base, modelInfo: [info] })] }).providers[0];
    expect(mapped.model_info).toEqual(expected);
    expect(mapped).toMatchObject(base);
    expect(map({ providers: [prov({ ...base, modelInfo: [mi({ id: "large-4", effortLevels: [] })] })] }).providers[0].model_info?.["large-4"].efforts).toBeUndefined();

    const legacyInfo = map({
      providers: [prov({ models: ["large-4", "large-3"], modelInfo: [mi({ id: "large-4", displayName: "Kestrel Large 4", legacy: false }), mi({ id: "large-3", displayName: "Kestrel Large 3", legacy: true })] })],
    }).providers[0].model_info!;
    expect(legacyInfo["large-4"]).toMatchObject({ name: "Kestrel Large 4", legacy: false });
    expect(legacyInfo["large-3"]).toMatchObject({ name: "Kestrel Large 3", legacy: true });

    // Wire billing strings normalize to user labels; partial or mixed model billing falls back to Managed by provider.
    const billingCases = map({
      providers: [
        prov({ id: "claude-code", harness: true, models: ["m1"], modelInfo: [mi({ id: "m1", billing: "unknown" })] }),
        prov({ id: "openai", harness: false, models: ["m1"], modelInfo: [mi({ id: "m1", billing: "api" })] }),
        prov({ id: "plan", harness: true, models: ["m1"], modelInfo: [mi({ id: "m1", billing: "subscription" })] }),
        prov({ id: "partial", harness: true, models: ["m1", "m2"], modelInfo: [mi({ id: "m1", billing: "subscription" })] }),
        prov({ id: "mixed", harness: true, models: ["m1", "m2"], modelInfo: [mi({ id: "m1", billing: "subscription" }), mi({ id: "m2", billing: "api" })] }),
      ],
    }).providers.map((p) => [p.id, p.billing]);
    expect(billingCases).toEqual([
      ["claude-code", "Managed by provider"],
      ["openai", "Pay per token"],
      ["plan", "Subscription"],
      ["partial", "Managed by provider"],
      ["mixed", "Managed by provider"],
    ]);

    expect(
      map({
        providers: [prov({ id: "antigravity", available: false, models: [], reason: "unauthenticated" })],
      }).providers[0].reason,
    ).toBe("unauthenticated");
  });

  it("maps followed session modes, effort, turn timing, and connection statuses", () => {
    const memory = createClientMemory();
    expect(mapSnapshot(snapshot({ followed: "s1", session: session(false) }), memory).followed!).toMatchObject({
      session: "s1", turn: null, effort: null, modes: { permission: "Unknown", interaction: "Unknown" },
      queue: { steers: 1, follow_ups: 2 }, usage: { context_tokens: 1000, context_window: 200_000 },
    });
    memory.efforts.set("s1", "High");
    const live = mapSnapshot(snapshot({ followed: "s1", session: session(false, { permissionMode: "full_access", interactionMode: "plan" }) }), memory).followed!;
    expect([live.modes, live.effort]).toEqual([{ permission: "full_access", interaction: "plan" }, "High"]);

    observeTurn(snapshot({ session: session(true) }), memory, 10_000);
    expect(mapSnapshot(snapshot({ session: session(true) }), memory, 14_000).followed!.turn).toMatchObject({ partial: null, elapsed_ms: 4_000 });
    observeTurn(snapshot({ session: session(false) }), memory, 52_000);
    const done = mapSnapshot(snapshot({ session: session(false) }), memory, 53_000).followed!;
    expect([done.turn, done.durations]).toEqual([null, { u1: 42_000 }]);

    expect(map({ connection: "connecting to 127.0.0.1" }).server).toMatchObject({ kind: "starting" });
    expect(map({ connection: "reconnecting in 2 s" }).server).toMatchObject({ kind: "reconnecting" });
    expect(map({ connection: "the server stopped" }).server).toEqual({
      kind: "error",
      reason: "the server stopped",
      log_path: "/tmp/helyx/server.log",
    });
  });

  it("preserves defaultEffort and isolates paired remote servers from local folders", () => {
    const mapped = map({
      activeServer: { kind: "paired", name: "vps", address: "100.64.0.2:4443" },
      initialCwd: "/Users/dev/code/local-only",
      providers: [prov({ modelInfo: [{ id: "large-4", displayName: "Kestrel Large 4", billing: "unknown", contextWindow: null, effortLevels: ["low", "medium", "high", "max"], defaultEffort: "medium", legacy: false }] })],
      worktrees: [{ path: "/srv/my-worktree-tool", branch: "main", dirty: 0 }, { path: "/srv/app/.worktrees/fix", branch: "helyx/fix", dirty: 0 }],
      records: [rec("r1", { project: "my-worktree-tool", title: "Main", cwd: "/srv/my-worktree-tool", parent: null }), rec("r2", { project: "app", title: "WT", cwd: "/srv/app/.worktrees/fix", activeAt: 2, parent: null })],
    }, ["/Users/dev/local-folder"]);
    expect([mapped.providers[0].model_info?.["large-4"]?.default_effort, mapped.workspaces.initial]).toEqual(["medium", null]);
    for (const local of ["/Users/dev/code/local-only", "/Users/dev/local-folder"]) expect(mapped.projects.map((p) => p.id), local).not.toContain(local);
    expect([mapped.workspaces.threads.r1.worktree, mapped.workspaces.threads.r2.worktree]).toEqual([false, true]);
  });

  it("caches completed message identity across streams and invalidates on tool args or UI block edits", () => {
    const memory = createClientMemory();
    const mapRev = (revision: number, s: RawSession) => mapSnapshot(snapshot({ revision, followed: "s1", session: s }), memory).followed!;
    const s1 = mapRev(1, session(true, { partial: textMsg("a1", "hel") }));
    const s2 = mapRev(2, session(true, { partial: textMsg("a1", "hello") }));
    expect(s2.messages).toBe(s1.messages);
    expect(s2.messages[0]).toBe(s1.messages[0]);

    const m1 = mapRev(3, session(false, { messages: [toolMsg("ls", "first", false)] }));
    const m2 = mapRev(4, session(false, { messages: [toolMsg("pwd", "first", false)] }));
    const m3 = mapRev(5, session(false, { messages: [toolMsg("pwd", "second", true)] }));
    expect(m2.messages[0]).not.toBe(m1.messages[0]);
    expect(m2.messages[0].content[0]).toEqual({ type: "tool_call", id: "c1", name: "bash", arguments: { cmd: "pwd" } });
    expect(m3.messages[0]).not.toBe(m2.messages[0]);
    expect(m3.messages[0].ui_blocks).toEqual([{ kind: "plan", text: "second", steps: [{ text: "a", done: true }] }]);
  });
});

describe("the Tauri bridge", () => {
  it("sends session commands, null-answer fallbacks, and folder registration", async () => {
    const bridge = await initBridge({
      session: session(false, {
        asks: [
          { askId: "a1", callId: "c1", tool: "bash", request: { kind: "approval", text: "", tool: "bash", provider: null, arguments: "ls" } },
          { askId: "a2", callId: "c2", tool: "question", request: { kind: "form", text: "", questions: [] } },
        ],
      }),
    });
    const cases: [string, () => Promise<unknown>, string, Record<string, unknown>][] = [
      ["followSession", () => bridge.followSession("s1"), "follow_session", { sessionId: "s1" }],
      ["resumeSession", () => bridge.resumeSession("s1"), "resume_session", { sessionId: "s1" }],
      ["sendMessage steer", () => bridge.sendMessage("s1", "Hi", "steer"), "send_message", { sessionId: "s1", text: "Hi", kind: "steer" }],
      ["answerAsk allow", () => bridge.answerAsk("s1", "a1", { decision: "allow" }), "answer_ask", { sessionId: "s1", askId: "a1", answer: { decision: "allow" } }],
      ["answerAsk null approval", () => bridge.answerAsk("s1", "a1", null), "answer_ask", { sessionId: "s1", askId: "a1", answer: { decision: "deny" } }],
      ["answerAsk null form", () => bridge.answerAsk("s1", "a2", null), "answer_ask", { sessionId: "s1", askId: "a2", answer: { cancelled: true } }],
      ["abortTurn", () => bridge.abortTurn("s1"), "abort_turn", { sessionId: "s1" }],
      ["organizeSession", () => bridge.organizeSession("s1", { action: "snooze", until: 99 }), "organize_session", { sessionId: "s1", action: "snooze", snoozedUntil: 99 }],
      ["openInFinder", () => bridge.openInFinder("/tmp/x"), "open_in_finder", { path: "/tmp/x" }],
    ];
    for (const [label, run, command, args] of cases) { await run(); expect(last(), label).toEqual({ command, args }); }
    await expect(bridge.addProject("/Users/dev/notes")).resolves.toEqual({ id: "/Users/dev/notes", name: "notes" });
    expect((await bridge.getSnapshot()).projects.map((p) => p.name)).toContain("notes");
  });

  it("updates model effort and modes, resetting on instance change or refusal", async () => {
    const bridge = await initBridge();
    const updates: [string, () => Promise<void>, string, Record<string, unknown>][] = [
      ["setModel omits effort", () => bridge.setModel("s1", "kestrel/large-4"), "set_model", { sessionId: "s1", model: "kestrel/large-4" }],
      ["setModel sets effort", () => bridge.setModel("s1", "kestrel/large-4", "High"), "set_model", { sessionId: "s1", model: "kestrel/large-4", effort: "High" }],
      ["setMode permission", () => bridge.setMode("s1", { permission: "full_access" }), "set_mode", { sessionId: "s1", permissionMode: "full_access", interactionMode: null }],
      ["setMode interaction", () => bridge.setMode("s1", { interaction: "plan" }), "set_mode", { sessionId: "s1", permissionMode: null, interactionMode: "plan" }],
    ];
    for (const [label, run, command, args] of updates) { await run(); expect(last(), label).toEqual({ command, args }); }
    expect((await bridge.getSnapshot()).followed).toMatchObject({ effort: "High", modes: { permission: "full_access", interaction: "plan" } });
    await bridge.setModel("s1", "kestrel/small-4", null);
    expect((await bridge.getSnapshot()).followed?.effort).toBeNull();

    const restarted = await initBridge({ session: session(false, { instanceId: "one", permissionMode: "supervised" }) });
    await restarted.setMode("s1", { permission: "full_access" });
    expect((await restarted.getSnapshot()).followed?.modes.permission).toBe("full_access");
    raw = { ...raw, session: session(false, { instanceId: "two", permissionMode: "supervised" }) };
    expect((await restarted.getSnapshot()).followed?.modes.permission).toBe("supervised");

    const refused = await initBridge({ session: session(false, { instanceId: "one", permissionMode: "supervised" }), outcomes: [{ send: 1, state: "failed", reason: "forbidden" }] });
    await expect(refused.setMode("s1", { permission: "full_access" })).rejects.toThrow("forbidden");
    expect((await refused.getSnapshot()).followed?.modes.permission).toBe("supervised");
  });

  it("starts sessions with explicit folder/worktree or without a cwd on local and remote servers", async () => {
    const startCases: [string, StartRequest, Record<string, unknown>, string, Partial<RawAppSnapshot>?][] = [
      ["explicit cwd + worktree", { prompt: "Go", model: "kestrel/large-4", effort: "High", modes: { permission: "auto" }, cwd: "/code/x", worktree: { base: "main" } }, { cwd: "/code/x", model: "kestrel/large-4", worktree: true, base: "main", permissionMode: "auto", interactionMode: null, prompt: "Go", effort: "High" }, "s9"],
      ["local server without cwd", { prompt: "Go", model: "kestrel/large-4" }, { cwd: null, model: "kestrel/large-4", worktree: false, base: null, permissionMode: "auto_accept_edits", interactionMode: null, prompt: "Go" }, "s8"],
      ["remote server without cwd", { prompt: "Go", model: "kestrel/large-4", effort: null }, { cwd: null, model: "kestrel/large-4", worktree: false, base: null, permissionMode: "auto_accept_edits", interactionMode: null, prompt: "Go" }, "s7", { activeServer: { kind: "paired", name: "vps", address: "100.64.0.2:4443" } }],
    ];
    for (const [label, req, expectedArgs, nextSession, extra] of startCases) {
      const bridge = await initBridge(extra);
      const started = bridge.startSession(req);
      await vi.waitFor(() => expect(last()?.command, label).toBe("start_session"));
      expect(last().args, label).toEqual(expectedArgs);
      emitRev(2, { followed: nextSession });
      await expect(started, label).resolves.toEqual({ session: nextSession });
    }
  });

  it("invokes custom ops, matches out-of-order replies, parses extension errors, and handles delayed replies", async () => {
    const bridge = await initBridge({
      replies: [{ send: 2, seq: 1, kind: "custom", op: "todo.list", result: { items: [] } }, { send: 1, seq: 2, kind: "custom", op: "todo.add", result: { item_id: 4 } }],
    });
    expect((await bridge.invoke<{ item_id: number }>("todo.add", { title: "milk" })).item_id).toBe(4);
    expect(calls[0]).toEqual({ command: "invoke_op", args: { op: "todo.add", paramsJson: '{"title":"milk"}' } });
    await expect(bridge.invoke("todo.list")).resolves.toEqual({ items: [] });
    expect(last()).toEqual({ command: "invoke_op", args: { op: "todo.list", paramsJson: "{}" } });
    await expect(bridge.invokeOp("todo.clear")).resolves.toBe(3);
    await expect(bridge.invokeOp("todo.bad", { n: 1n })).rejects.toThrow();

    const errBridge = await initBridge();
    const errCases: [string, string, string, Record<string, unknown>, boolean][] = [
      ["snake_case code", "todo.add", "todo_list_full: 100 items: no more", { code: "todo_list_full", message: "100 items: no more" }, true],
      ["unstructured reason", "todo.add", "the reply was lost", { code: null, message: "the reply was lost" }, false],
      ["dotted/hyphenated code", "todo.get", "todo.not-found: missing item", { code: "todo.not-found", message: "missing item" }, true],
    ];
    for (let i = 0; i < errCases.length; i++) {
      const [label, op, reason, expected, checkInstance] = errCases[i];
      raw.outcomes.push({ send: i + 1, state: "failed", reason });
      const err = await errBridge.invoke(op, i === 0 ? { title: "milk" } : undefined).catch((e: unknown) => e);
      if (checkInstance) expect(err, label).toBeInstanceOf(InvokeError);
      expect(err, label).toMatchObject(expected);
    }

    calls.length = 0; eventListeners.clear(); raw = snapshot({ followed: "s1", session: session(false) });
    const pending = createTauriBridge().invoke<{ ok: boolean }>("todo.slow", { id: 1 });
    await vi.waitFor(() => expect(eventListeners.get("helyx:state")?.size).toBe(1));
    emitRev(2, { replies: [{ send: 1, seq: 1, kind: "custom", op: "todo.slow", result: { ok: true } }] });
    await expect(pending).resolves.toEqual({ ok: true });
    expect(eventListeners.get("helyx:state")?.size ?? 0).toBe(0);

    const diffBridge = await initBridge();
    raw.replies.push(
      { send: 2, seq: 1, kind: "git_diff", diff: "branch", truncated: false, files: [] },
      { send: 1, seq: 2, kind: "git_diff", diff: "local", truncated: false, files: [] },
    );
    expect((await Promise.all([diffBridge.gitDiff("/r", "uncommitted"), diffBridge.gitDiff("/r", "branch")])).map((r) => r.diff)).toEqual(["local", "branch"]);
  });

  it("sends git, checkpoint, search, /btw, and /handoff commands and maps replies", async () => {
    const bridge = await initBridge();
    const cases: [string, RawReply, () => Promise<unknown>, unknown, string, Record<string, unknown>][] = [
      ["gitDiff", { send: 1, seq: 1, kind: "git_diff", diff: "", truncated: false, files: [] }, () => bridge.gitDiff("/code/x", "branch"), { diff: "", truncated: false, files: [] }, "git_diff", { cwd: "/code/x", scope: "branch", base: null }],
      ["gitCommit", { send: 2, seq: 2, kind: "git_commit", sha: "4be1d07" }, () => bridge.gitCommit("/code/x", "feat: x", ["x"]), "4be1d07", "git_commit", { cwd: "/code/x", message: "feat: x", paths: ["x"] }],
      ["gitPush", { send: 3, seq: 3, kind: "git_push", output: "pushed" }, () => bridge.gitPush("/code/x"), "pushed", "git_push", { cwd: "/code/x" }],
      ["checkpointsList", { send: 4, seq: 4, kind: "checkpoints_list", checkpoints: [{ turnId: "t1", refName: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", createdAt: 5 }] }, () => bridge.checkpointsList("s1"), [{ turn_id: "t1", ref_name: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", created_at: 5 }], "checkpoints_list", { sessionId: "s1" }],
      ["checkpointsDiff range", { send: 5, seq: 5, kind: "checkpoints_diff", diff: "d", truncated: false }, () => bridge.checkpointsDiff("s1", "t1", "t2"), { diff: "d", truncated: false }, "checkpoints_diff", { sessionId: "s1", from: "t1", to: "t2" }],
      ["checkpointsDiff worktree", { send: 6, seq: 6, kind: "checkpoints_diff", diff: "d", truncated: false }, () => bridge.checkpointsDiff("s1", "t1"), { diff: "d", truncated: false }, "checkpoints_diff", { sessionId: "s1", from: "t1", to: null }],
      ["checkpointsRestore", { send: 7, seq: 7, kind: "checkpoints_restore", turnId: "t1" }, () => bridge.checkpointsRestore("s1", "t1"), undefined, "checkpoints_restore", { sessionId: "s1", turnId: "t1" }],
      ["searchSessions", { send: 8, seq: 8, kind: "sessions_search", hits: [] }, () => bridge.searchSessions("race"), [], "search_sessions", { query: "race", limit: 25 }],
      ["aside", { send: 9, seq: 9, kind: "aside", text: "Short answer" }, () => bridge.sendMessage("s1", "Why?", "aside"), { kind: "aside", answer: "Short answer" }, "send_message", { sessionId: "s1", text: "Why?", kind: "aside" }],
      ["handoff", { send: 10, seq: 10, kind: "handoff", prompt: "Continue", sourceSession: "s1" }, () => bridge.sendMessage("s1", "", "handoff"), { kind: "handoff", prompt: "Continue", source_session: "s1" }, "send_message", { sessionId: "s1", text: "", kind: "handoff" }],
    ];
    for (const [label, reply, run, expected, command, args] of cases) {
      raw.replies.push(reply);
      await expect(run(), label).resolves.toEqual(expected);
      expect(last(), label).toEqual({ command, args });
    }
  });

  it("deduplicates helyx:state listeners, syncs waitFor revisions, and recovers from listen failures", async () => {
    const b1 = await initBridge();
    const seen: number[] = [];
    const off1 = await b1.onState(() => seen.push(1));
    const pending = b1.invoke<{ ok: boolean }>("todo.slow");
    await vi.waitFor(() => expect(calls.some((c) => c.command === "invoke_op")).toBe(true));
    expect(eventListeners.get("helyx:state")?.size).toBe(1);
    const before = snapshotCalls();
    emitRev(2, { replies: [{ send: 1, seq: 1, kind: "custom", op: "todo.slow", result: { ok: true } }] });
    await expect(pending).resolves.toEqual({ ok: true });
    expect([snapshotCalls() - before, seen.length]).toEqual([1, 1]);
    off1();
    expect(eventListeners.get("helyx:state")?.size ?? 0).toBe(0);

    const b2 = await initBridge({ revision: 1 });
    const received: string[] = [];
    const off2 = await b2.onState((s) => received.push(s.followed?.model ?? ""));
    raw = snapshot({ revision: 2, followed: "s1", session: session(false, { model: "kestrel/new" }), replies: [{ send: 1, seq: 1, kind: "custom", op: "todo.fast", result: { ok: true } }] });
    await expect(b2.invoke<{ ok: boolean }>("todo.fast")).resolves.toEqual({ ok: true });
    expect(received).toEqual(["kestrel/new"]);
    const countBefore = snapshotCalls();
    emitEvent("helyx:state", 2);
    await Promise.resolve();
    expect([snapshotCalls(), received]).toEqual([countBefore, ["kestrel/new"]]);
    off2();

    const b3 = await initBridge();
    vi.mocked(listen).mockRejectedValueOnce(new Error("tauri listen failed"));
    await expect(b3.onState(() => {})).rejects.toThrow("tauri listen failed");
    const off3 = await b3.onState(() => {});
    expect(eventListeners.get("helyx:state")?.size).toBe(1);
    off3();
  });

  it("skips stale helyx:state revisions and coalesces in-flight get_snapshot calls", async () => {
    const bridge = await initBridge({ revision: 5, session: session(true) });
    const states: string[] = [];
    const off = await bridge.onState((s) => states.push(s.followed?.turn?.partial?.content[0]?.type === "text" ? s.followed.turn.partial.content[0].text : ""));
    const countBefore = snapshotCalls();
    emitEvent("helyx:state", 4); emitEvent("helyx:state", 5);
    await Promise.resolve();
    expect(snapshotCalls()).toBe(countBefore);

    const resolvers: ((snap: RawAppSnapshot) => void)[] = [];
    let snapCalls = 0;
    try {
      await withInvoke(
        (orig) => (cmd, args, opts) => (cmd !== "get_snapshot" ? orig(cmd, args, opts) : ++snapCalls <= 2 ? new Promise<RawAppSnapshot>((r) => { resolvers.push(r); }) : Promise.resolve(raw)),
        async () => {
          for (const rev of [6, 7, 8, 9]) emitEvent("helyx:state", rev);
          expect(snapCalls).toBe(1);
          resolvers[0](snapshot({ revision: 6, followed: "s1", session: session(true, { partial: textMsg("a1", "v6") }) }));
          await vi.waitFor(() => expect(snapCalls).toBe(2));
          resolvers[1](snapshot({ revision: 9, followed: "s1", session: session(true, { partial: textMsg("a1", "v9") }) }));
          await vi.waitFor(() => expect(states).toEqual(["v6", "v9"]));
          expect(snapCalls).toBe(2);
        },
      );
    } finally { off(); }
  });

  it("aligns OP_TIMEOUT_MS with wire bounds and enforces extended and unbounded timeouts", async () => {
    const bounds = JSON.parse(readFileSync(resolve(__dirname, "../../../../test/fixtures/wire/bounds.json"), "utf8")) as { deadlines_ms: Record<string, number> };
    const longDeadlines = Object.entries(bounds.deadlines_ms).filter(([, ms]) => ms > 15_000);
    expect(Object.keys(OP_TIMEOUT_MS).sort()).toEqual(longDeadlines.map(([op]) => op).sort());
    for (const [op, deadline] of longDeadlines) expect(OP_TIMEOUT_MS[op as keyof typeof OP_TIMEOUT_MS], op).toBe(deadline + OP_TIMEOUT_MARGIN_MS);

    vi.useFakeTimers();
    let nextSend = 0;
    try {
      await withInvoke(
        () => async (command, args) => (command === "get_snapshot" ? raw : (calls.push({ command, args: args as Record<string, unknown> | undefined }), ++nextSend)),
        async () => {
          const bridge = await initBridge();
          const longOps: [string, () => Promise<unknown>, number, number, Partial<RawAppSnapshot>, unknown][] = [
            ["checkpointsRestore (220s)", () => bridge.checkpointsRestore("s1", "t1"), 220_000, 2, { replies: [{ send: 1, seq: 1, kind: "checkpoints_restore", turnId: "t1" }] }, undefined],
            ["gitCommit (95s)", () => bridge.gitCommit("/code/x", "feat: x", ["x"]), 95_000, 3, { replies: [{ send: 2, seq: 2, kind: "git_commit", sha: "abc1234" }] }, "abc1234"],
            ["abortTurn (46s)", () => bridge.abortTurn("s1"), 46_000, 4, { outcomes: [{ send: 3, state: "ok", reason: null }] }, undefined],
            ["resumeSession unbounded (120s)", () => bridge.resumeSession("s2"), 120_000, 5, { outcomes: [{ send: 4, state: "ok", reason: null }] }, undefined],
          ];
          for (const [label, run, waitMs, rev, patch, expected] of longOps) {
            const promise = run();
            await vi.advanceTimersByTimeAsync(waitMs);
            emitRev(rev, patch);
            await expect(promise, label).resolves.toEqual(expected);
          }
          const rejection = expect(bridge.sendMessage("s1", "why?", "aside")).rejects.toThrow("Timed out waiting for server reply");
          await vi.advanceTimersByTimeAsync(OP_TIMEOUT_MS["session.aside"]);
          await rejection;

          const started = bridge.startSession({ cwd: "/code/x", model: "fake/echo", prompt: "" });
          await vi.advanceTimersByTimeAsync(120_000);
          emitRev(6, { connection: "disconnected" });
          await expect(started).rejects.toThrow("Connection closed");
        },
      );
    } finally { vi.useRealTimers(); }
  });
});

describe("Browser Preview Mode", () => {
  it("serves mock state, persists session model/modes, and lists turn checkpoints", async () => {
    const bridge = createMockBridge();
    const state = await bridge.getSnapshot();
    expect(state.threads.length).toBeGreaterThan(8);
    expect(state.projects.map((p) => p.name)).toEqual(["helyx", "ledger-api", "field-notes"]);
    expect(state.providers.some((p) => Object.values(p.model_info ?? {}).some((m) => m.efforts?.length))).toBe(true);
    expect([state.threads.every((t) => state.workspaces.threads[t.session]), state.threads.some((t) => t.parent?.kind === "child")]).toEqual([true, true]);

    await bridge.followSession("s-replay");
    await bridge.setModel("s-replay", "kestrel/large-4", "Max");
    await bridge.setMode("s-replay", { permission: "full_access" });
    expect((await bridge.getSnapshot()).followed).toMatchObject({ model: "kestrel/large-4", effort: "Max", modes: { permission: "full_access", interaction: "default" } });
    expect([await bridge.checkpointsList("s-checkpoints"), await bridge.checkpointsList("s-regions")].map((l) => l.length)).toEqual([1, 1]);
  });
});
