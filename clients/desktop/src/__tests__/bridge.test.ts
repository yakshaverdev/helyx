import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import {
  OP_TIMEOUT_MARGIN_MS,
  OP_TIMEOUT_MS,
  createClientMemory,
  createTauriBridge,
  mapMenuId,
  mapSnapshot,
  observeTurn,
  type RawAppSnapshot,
} from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";

const calls: { command: string; args: Record<string, unknown> | undefined }[] = [];
const eventListeners = new Map<string, Set<(event: { payload: unknown }) => void>>();
let raw: RawAppSnapshot;

function emitEvent(name: string, payload: unknown) {
  for (const cb of eventListeners.get(name) ?? []) cb({ payload });
}

vi.mock("@tauri-apps/api/core", () => ({
  // Each command gives a send id; the next snapshot says that each send is done.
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
    let set = eventListeners.get(name);
    if (!set) {
      set = new Set();
      eventListeners.set(name, set);
    }
    set.add(cb);
    return () => {
      set?.delete(cb);
    };
  }),
}));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(async () => null) }));

const INBOX = { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, unread: false, state: "active" as const };

function snapshot(partial: Partial<RawAppSnapshot> = {}): RawAppSnapshot {
  return {
    revision: 1,
    dataDir: "/tmp/helyx",
    initialCwd: "/Users/dev/code/helyx",
    connection: "connected",
    hasRecords: true,
    followed: null,
    providers: [{ id: "kestrel", harness: true, available: true, models: ["large-4"] }],
    records: [
      { session: "s1", project: null, title: "Test Thread", cwd: "/Users/dev/code/helyx", model: "kestrel/large-4", prompt: "Hello", activeAt: 1000, status: "idle", inbox: INBOX },
      { session: "s2", project: "ledger", title: "", cwd: "/Users/dev/code/ledger-api/.worktrees/x", model: "kestrel/large-4", prompt: "Fix it", activeAt: 900, status: "waiting", parent: { session: "s1", kind: "child" }, inbox: { ...INBOX, pinned: true, state: "waiting" } },
    ],
    live: [],
    saved: [],
    worktrees: [
      { path: "/Users/dev/code/helyx", branch: "main", dirty: 2 },
      { path: "/Users/dev/code/ledger-api/.worktrees/x", branch: "wt/x", dirty: 0 },
    ],
    outcomes: [],
    replies: [],
    session: null,
    ...partial,
  };
}

const session = (running: boolean): NonNullable<RawAppSnapshot["session"]> => ({
  id: "s1",
  model: "kestrel/large-4",
  running,
  asks: [],
  messages: [{ id: "u1", role: "user", content: [{ type: "text", text: "Hello" }] }],
  partial: null,
  queue: { steers: 1, followUps: 2 },
  usage: { contextTokens: 1000, contextWindow: 200_000 },
});

describe("mapMenuId", () => {
  it("maps the native menu ids of src-tauri", () => {
    expect(mapMenuId("app.settings")).toBe("settings");
    expect(mapMenuId("file.new_thread")).toBe("new_thread");
    expect(mapMenuId("edit.search_threads")).toBe("command_palette");
    expect(mapMenuId("view.diff_drawer")).toBe("diff_drawer");
    expect(mapMenuId("view.terminal")).toBeNull();
    expect(mapMenuId("thread.aside")).toBe("side_chat");
    expect(mapMenuId("unknown.item")).toBeNull();
  });
});

describe("mapSnapshot", () => {
  it("keeps the Workspace facts out of the thread", () => {
    const state = mapSnapshot(snapshot(), createClientMemory());
    expect(Object.keys(state.threads[0]).sort()).toEqual(["active_at", "inbox", "model", "parent", "project", "session", "status", "title"]);
    expect(state.workspaces.threads.s1).toEqual({ cwd: "/Users/dev/code/helyx", branch: "main", worktree: false, dirty: 2 });
    expect(state.workspaces.threads.s2).toMatchObject({ branch: "wt/x", worktree: true });
    expect(state.workspaces.initial).toBe("/Users/dev/code/helyx");
  });

  it("maps the records to threads with their marks", () => {
    const state = mapSnapshot(snapshot(), createClientMemory());
    expect(state.server).toEqual({ kind: "connected", remote: null });
    expect(state.threads[0]).toMatchObject({ session: "s1", title: "Test Thread", parent: null, status: "idle" });
    expect(state.threads[1]).toMatchObject({ title: "Fix it", status: "waiting", parent: { session: "s1", kind: "child" }, inbox: { pinned: true, state: "waiting" } });
  });

  it("names the project of a thread: the project of the record, else its folder", () => {
    const state = mapSnapshot(snapshot(), createClientMemory(["/Users/dev/notes"]));
    expect(state.threads.map((t) => t.project)).toEqual(["/Users/dev/code/helyx", "ledger"]);
    expect(state.projects).toEqual([
      { id: "/Users/dev/code/helyx", name: "helyx" },
      { id: "/Users/dev/notes", name: "notes" },
      { id: "ledger", name: "ledger" },
    ]);
    expect(state.workspaces.projects.ledger.path).toBe("/Users/dev/code/ledger-api/.worktrees/x");
  });

  it("maps live and saved sessions when the server gives no records", () => {
    const state = mapSnapshot(
      snapshot({ hasRecords: false, records: [], live: [{ id: "l1", cwd: "/a", model: "m", running: true }], saved: [{ id: "l1", cwd: "/a", model: "m", mtime: 5, prompt: "dup" }, { id: "v1", cwd: "/b", model: "m", mtime: 7, prompt: "Saved" }] }),
      createClientMemory(),
    );
    expect(state.threads.map((t) => [t.session, t.status, t.title])).toEqual([
      ["l1", "running", "l1"],
      ["v1", "stopped", "Saved"],
    ]);
  });

  it("maps a provider with no model info", () => {
    const [provider] = mapSnapshot(snapshot(), createClientMemory()).providers;
    expect(provider).toEqual({ id: "kestrel", name: undefined, harness: true, available: true, models: ["large-4"], model_info: undefined, billing: undefined, limit: undefined });
  });

  it("maps the optional model info, as a record or as a list", () => {
    const info = { name: "Kestrel Large 4", contextWindow: 400_000, efforts: ["Low", "High"] };
    const expected = { "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: ["Low", "High"] } };
    const base = { id: "kestrel", harness: true, available: true, models: ["large-4"], name: "Kestrel", billing: "Subscription", limit: { text: "62%", reached: false } };
    const asRecord = mapSnapshot(snapshot({ providers: [{ ...base, modelInfo: { "large-4": info } }] }), createClientMemory()).providers[0];
    const asList = mapSnapshot(snapshot({ providers: [{ ...base, modelInfo: [{ id: "large-4", ...info }] }] }), createClientMemory()).providers[0];
    expect(asRecord.model_info).toEqual(expected);
    expect(asList.model_info).toEqual(expected);
    expect(asRecord).toMatchObject({ name: "Kestrel", billing: "Subscription", limit: { text: "62%", reached: false } });
    const noEfforts = mapSnapshot(snapshot({ providers: [{ ...base, modelInfo: { "large-4": { efforts: [] } } }] }), createClientMemory()).providers[0];
    expect(noEfforts.model_info?.["large-4"].efforts).toBeUndefined();
  });

  it("maps the display name and the `legacy` flag of a model, and keeps the flag absent when the server gives none", () => {
    const base = { id: "kestrel", harness: true, available: true, models: ["large-4", "large-3", "small-4"] };
    const modelInfo = { "large-4": { displayName: "Kestrel Large 4", name: "large-4", legacy: false }, "large-3": { displayName: "Kestrel Large 3", legacy: true }, "small-4": { name: "Kestrel Small 4", legacy: null } };
    const info = mapSnapshot(snapshot({ providers: [{ ...base, modelInfo }] }), createClientMemory()).providers[0].model_info!;
    expect(info["large-4"]).toMatchObject({ name: "Kestrel Large 4", legacy: false });
    expect(info["large-3"]).toMatchObject({ name: "Kestrel Large 3", legacy: true });
    expect(info["small-4"].name).toBe("Kestrel Small 4");
    expect("legacy" in info["small-4"]).toBe(false);
  });

  it("uses the server modes for a followed session and never guesses missing access", () => {
    const memory = createClientMemory();
    const plain = mapSnapshot(snapshot({ followed: "s1", session: session(false) }), memory).followed!;
    expect(plain).toMatchObject({ session: "s1", turn: null, effort: null, modes: { permission: "Unknown", interaction: "Unknown" }, queue: { steers: 1, follow_ups: 2 }, usage: { context_tokens: 1000, context_window: 200_000 } });
    const live = { ...session(false), permissionMode: "full_access", interactionMode: "plan" };
    memory.efforts.set("s1", "High");
    const set = mapSnapshot(snapshot({ followed: "s1", session: live }), memory).followed!;
    expect(set.modes).toEqual({ permission: "full_access", interaction: "plan" });
    expect(set.effort).toBe("High");
  });

  it("times a turn from the moment the client sees it run", () => {
    const memory = createClientMemory();
    observeTurn(snapshot({ session: session(true) }), memory, 10_000);
    const running = mapSnapshot(snapshot({ session: session(true) }), memory, 14_000).followed!;
    expect(running.turn).toMatchObject({ partial: null, elapsed_ms: 4_000 });
    observeTurn(snapshot({ session: session(false) }), memory, 52_000);
    const done = mapSnapshot(snapshot({ session: session(false) }), memory, 53_000).followed!;
    expect(done.turn).toBeNull();
    expect(done.durations).toEqual({ u1: 42_000 });
  });

  it("maps the connection line to the server status", () => {
    expect(mapSnapshot(snapshot({ connection: "connecting to 127.0.0.1" }), createClientMemory()).server.kind).toBe("starting");
    expect(mapSnapshot(snapshot({ connection: "reconnecting in 2 s" }), createClientMemory()).server.kind).toBe("reconnecting");
    expect(mapSnapshot(snapshot({ connection: "the server stopped" }), createClientMemory()).server).toEqual({ kind: "error", reason: "the server stopped", log_path: "/tmp/helyx/server.log" });
  });
});

describe("the Tauri bridge", () => {
  beforeEach(() => {
    calls.length = 0;
    raw = snapshot({ followed: "s1", session: session(false) });
  });
  const last = () => calls[calls.length - 1];

  it("sends each session command of src-tauri with its arguments", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    await bridge.followSession("s1");
    expect(last()).toEqual({ command: "follow_session", args: { sessionId: "s1" } });
    await bridge.resumeSession("s1");
    expect(last()).toEqual({ command: "resume_session", args: { sessionId: "s1" } });
    await bridge.sendMessage("s1", "Hi", "steer");
    expect(last()).toEqual({ command: "send_message", args: { sessionId: "s1", text: "Hi", kind: "steer" } });
    await bridge.answerAsk("s1", "a1", { decision: "allow" });
    expect(last()).toEqual({ command: "answer_ask", args: { sessionId: "s1", askId: "a1", answer: { decision: "allow" } } });
    await bridge.abortTurn("s1");
    expect(last()).toEqual({ command: "abort_turn", args: { sessionId: "s1" } });
    await bridge.organizeSession("s1", { action: "snooze", until: 99 });
    expect(last()).toEqual({ command: "organize_session", args: { sessionId: "s1", action: "snooze", snoozedUntil: 99 } });
    await bridge.openInFinder("/tmp/x");
    expect(last()).toEqual({ command: "open_in_finder", args: { path: "/tmp/x" } });
  });

  it("sends `effort` with set_model only when it is set", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    await bridge.setModel("s1", "kestrel/large-4");
    expect(last()).toEqual({ command: "set_model", args: { sessionId: "s1", model: "kestrel/large-4" } });
    await bridge.setModel("s1", "kestrel/large-4", "High");
    expect(last()).toEqual({ command: "set_model", args: { sessionId: "s1", model: "kestrel/large-4", effort: "High" } });
    expect((await bridge.getSnapshot()).followed?.effort).toBe("High");
    await bridge.setModel("s1", "kestrel/small-4", null);
    expect((await bridge.getSnapshot()).followed?.effort).toBeNull();
  });

  it("sends the modes of a session by their key", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    await bridge.setMode("s1", { permission: "full_access" });
    expect(last()).toEqual({ command: "set_mode", args: { sessionId: "s1", permissionMode: "full_access", interactionMode: null } });
    await bridge.setMode("s1", { interaction: "plan" });
    expect(last()).toEqual({ command: "set_mode", args: { sessionId: "s1", permissionMode: null, interactionMode: "plan" } });
    expect((await bridge.getSnapshot()).followed?.modes).toEqual({ permission: "full_access", interaction: "plan" });
  });

  it("drops a previous mode when the same session resumes in a new instance", async () => {
    const bridge = createTauriBridge();
    raw.session = { ...session(false), instanceId: "one", permissionMode: "supervised" };
    await bridge.getSnapshot();
    await bridge.setMode("s1", { permission: "full_access" });
    expect((await bridge.getSnapshot()).followed?.modes.permission).toBe("full_access");
    raw = { ...raw, session: { ...session(false), instanceId: "two", permissionMode: "supervised" } };
    expect((await bridge.getSnapshot()).followed?.modes.permission).toBe("supervised");
  });

  it("keeps the server mode after a refused change", async () => {
    const bridge = createTauriBridge();
    raw.session = { ...session(false), instanceId: "one", permissionMode: "supervised" };
    raw.outcomes.push({ send: 1, state: "failed", reason: "forbidden" });
    await bridge.getSnapshot();
    await expect(bridge.setMode("s1", { permission: "full_access" })).rejects.toThrow("forbidden");
    expect((await bridge.getSnapshot()).followed?.modes.permission).toBe("supervised");
  });

  it("starts a session with a folder, a worktree, and modes", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    const started = bridge.startSession({ prompt: "Go", model: "kestrel/large-4", effort: "High", modes: { permission: "auto" }, cwd: "/code/x", worktree: { base: "main" } });
    await vi.waitFor(() => expect(last()?.command).toBe("start_session"));
    expect(last().args).toEqual({ cwd: "/code/x", model: "kestrel/large-4", worktree: true, base: "main", permissionMode: "auto", interactionMode: null, prompt: "Go", effort: "High" });
    raw.followed = "s9";
    await expect(started).resolves.toEqual({ session: "s9" });
  });

  it("never refuses a thread with no folder: it uses the folder of the server", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    void bridge.startSession({ prompt: "Go", model: "kestrel/large-4" });
    await vi.waitFor(() => expect(last()?.command).toBe("start_session"));
    expect(last().args).toEqual({ cwd: "/Users/dev/code/helyx", model: "kestrel/large-4", worktree: false, base: null, permissionMode: "auto_accept_edits", interactionMode: null, prompt: "Go" });
  });

  it("invokes a custom op and gives its result by send id", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    raw.replies.push(
      { send: 2, seq: 1, kind: "custom", op: "todo.list", result: { items: [] } },
      { send: 1, seq: 2, kind: "custom", op: "todo.add", result: { item_id: 4 } },
    );
    const added = await bridge.invoke<{ item_id: number }>("todo.add", { title: "milk" });
    expect(calls[0]).toEqual({ command: "invoke_op", args: { op: "todo.add", paramsJson: '{"title":"milk"}' } });
    expect(added.item_id).toBe(4);
    await expect(bridge.invoke("todo.list")).resolves.toEqual({ items: [] });
    expect(last()).toEqual({ command: "invoke_op", args: { op: "todo.list", paramsJson: "{}" } });
    await expect(bridge.invokeOp("todo.clear")).resolves.toBe(3);
    await expect(bridge.invokeOp("todo.bad", { n: 1n })).rejects.toThrow();
  });

  it("rejects a custom op with the error code of its extension", async () => {
    const bridge = createTauriBridge();
    raw.outcomes.push({ send: 1, state: "failed", reason: "todo_list_full: 100 items: no more" });
    await bridge.getSnapshot();
    const full = await bridge.invoke("todo.add", { title: "milk" }).catch((error: unknown) => error);
    expect(full).toBeInstanceOf(InvokeError);
    expect(full).toMatchObject({ code: "todo_list_full", message: "100 items: no more" });
    // A send with no answer of the server has no code.
    raw.outcomes.push({ send: 2, state: "failed", reason: "the reply was lost" });
    const lost = await bridge.invoke("todo.add").catch((error: unknown) => error);
    expect(lost).toMatchObject({ code: null, message: "the reply was lost" });
    // Dotted and hyphenated extension codes also parse cleanly.
    raw.outcomes.push({ send: 3, state: "failed", reason: "todo.not-found: missing item" });
    const dotted = await bridge.invoke("todo.get").catch((error: unknown) => error);
    expect(dotted).toBeInstanceOf(InvokeError);
    expect(dotted).toMatchObject({ code: "todo.not-found", message: "missing item" });
  });

  it("delivers a delayed invoke reply even when no onState listener is registered", async () => {
    eventListeners.clear();
    const bridge = createTauriBridge();
    const pending = bridge.invoke<{ ok: boolean }>("todo.slow", { id: 1 });
    await vi.waitFor(() => expect(eventListeners.get("helyx:state")?.size).toBe(1));
    raw.replies.push({ send: 1, seq: 1, kind: "custom", op: "todo.slow", result: { ok: true } });
    emitEvent("helyx:state", 2);
    await expect(pending).resolves.toEqual({ ok: true });
    expect(eventListeners.get("helyx:state")?.size ?? 0).toBe(0);
  });

  it("matches out of order diff replies by send id", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    raw.replies.push(
      { send: 2, seq: 1, kind: "git_diff", diff: "branch", truncated: false, files: [] },
      { send: 1, seq: 2, kind: "git_diff", diff: "local", truncated: false, files: [] },
    );
    const results = await Promise.all([bridge.gitDiff("/r", "uncommitted"), bridge.gitDiff("/r", "branch")]);
    expect(results.map((r) => r.diff)).toEqual(["local", "branch"]);
  });

  it("sends the Git and checkpoint commands and reads their replies", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    const reply = (entry: RawAppSnapshot["replies"][number]) => raw.replies.push(entry);

    reply({ send: 1, seq: 1, kind: "git_diff", diff: "", truncated: false, files: [] });
    await expect(bridge.gitDiff("/code/x", "branch")).resolves.toEqual({ diff: "", truncated: false, files: [] });
    expect(last()).toEqual({ command: "git_diff", args: { cwd: "/code/x", scope: "branch", base: null } });

    reply({ send: 2, seq: 2, kind: "git_commit", sha: "4be1d07" });
    await expect(bridge.gitCommit("/code/x", "feat: x", ["x"])).resolves.toBe("4be1d07");
    expect(last()).toEqual({ command: "git_commit", args: { cwd: "/code/x", message: "feat: x", paths: ["x"] } });

    reply({ send: 3, seq: 3, kind: "git_push", output: "pushed" });
    await expect(bridge.gitPush("/code/x")).resolves.toBe("pushed");
    expect(last()).toEqual({ command: "git_push", args: { cwd: "/code/x" } });

    reply({ send: 4, seq: 4, kind: "checkpoints_list", checkpoints: [{ turnId: "t1", refName: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", createdAt: 5 }] });
    await expect(bridge.checkpointsList("s1")).resolves.toEqual([{ turn_id: "t1", ref_name: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", created_at: 5 }]);
    expect(last()).toEqual({ command: "checkpoints_list", args: { sessionId: "s1" } });

    reply({ send: 5, seq: 5, kind: "checkpoints_diff", diff: "d", truncated: false });
    await bridge.checkpointsDiff("s1", "t1", "t2");
    expect(last()).toEqual({ command: "checkpoints_diff", args: { sessionId: "s1", from: "t1", to: "t2" } });
    reply({ send: 6, seq: 6, kind: "checkpoints_diff", diff: "d", truncated: false });
    await bridge.checkpointsDiff("s1", "t1");
    expect(last().args).toEqual({ sessionId: "s1", from: "t1", to: null });

    reply({ send: 7, seq: 7, kind: "checkpoints_restore", turnId: "t1" });
    await bridge.checkpointsRestore("s1", "t1");
    expect(last()).toEqual({ command: "checkpoints_restore", args: { sessionId: "s1", turnId: "t1" } });

    reply({ send: 8, seq: 8, kind: "sessions_search", hits: [] });
    await expect(bridge.searchSessions("race")).resolves.toEqual([]);
    expect(last()).toEqual({ command: "search_sessions", args: { query: "race", limit: 25 } });
  });

  it("reads the answer of /btw and the prompt of /handoff from the replies", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    raw.replies.push({ send: 1, seq: 1, kind: "aside", text: "Short answer" });
    await expect(bridge.sendMessage("s1", "Why?", "aside")).resolves.toEqual({ kind: "aside", answer: "Short answer" });
    expect(last().args).toEqual({ sessionId: "s1", text: "Why?", kind: "aside" });
    raw.replies.push({ send: 2, seq: 2, kind: "handoff", prompt: "Continue", sourceSession: "s1" });
    await expect(bridge.sendMessage("s1", "", "handoff")).resolves.toEqual({ kind: "handoff", prompt: "Continue", source_session: "s1" });
  });

  it("denies an approval and cancels a form with a null answer", async () => {
    raw.session!.asks = [
      { askId: "a1", callId: "c1", tool: "bash", request: { kind: "approval", text: "", tool: "bash", provider: null, arguments: "ls" } },
      { askId: "a2", callId: "c2", tool: "question", request: { kind: "form", text: "", questions: [] } },
    ];
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    await bridge.answerAsk("s1", "a1", null);
    expect(last().args?.answer).toEqual({ decision: "deny" });
    await bridge.answerAsk("s1", "a2", null);
    expect(last().args?.answer).toEqual({ cancelled: true });
  });

  it("keeps an added folder as a project", async () => {
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    await expect(bridge.addProject("/Users/dev/notes")).resolves.toEqual({ id: "/Users/dev/notes", name: "notes" });
    expect((await bridge.getSnapshot()).projects.map((p) => p.name)).toContain("notes");
  });

  it("preserves defaultEffort from modelInfo and does not leak local folders to paired remote servers", async () => {
    const remoteRaw = snapshot();
    remoteRaw.activeServer = { kind: "paired", name: "vps", address: "100.64.0.2:4443" };
    remoteRaw.initialCwd = "/Users/dev/code/local-only";
    remoteRaw.providers[0].modelInfo = [
      { id: "large-4", displayName: "Kestrel Large 4", effortLevels: ["low", "medium", "high", "max"], defaultEffort: "medium" },
    ];
    remoteRaw.worktrees = [
      { path: "/srv/my-worktree-tool", branch: "main", dirty: 0 },
      { path: "/srv/app/.worktrees/fix", branch: "helyx/fix", dirty: 0 },
    ];
    remoteRaw.records = [
      { session: "r1", project: "my-worktree-tool", title: "Main", cwd: "/srv/my-worktree-tool", model: "kestrel/large-4", prompt: "", activeAt: 1, status: "idle", parent: null, inbox: { ...INBOX } },
      { session: "r2", project: "app", title: "WT", cwd: "/srv/app/.worktrees/fix", model: "kestrel/large-4", prompt: "", activeAt: 2, status: "idle", parent: null, inbox: { ...INBOX } },
    ];
    const mapped = mapSnapshot(remoteRaw, createClientMemory(["/Users/dev/local-folder"]));
    expect(mapped.providers[0].model_info?.["large-4"]?.default_effort).toBe("medium");
    expect(mapped.workspaces.initial).toBeNull();
    expect(mapped.projects.map((p) => p.id)).not.toContain("/Users/dev/code/local-only");
    expect(mapped.projects.map((p) => p.id)).not.toContain("/Users/dev/local-folder");
    expect(mapped.workspaces.threads.r1.worktree).toBe(false);
    expect(mapped.workspaces.threads.r2.worktree).toBe(true);
  });

  it("refuses to fall back to a local cwd when starting a session on a paired remote server", async () => {
    raw.activeServer = { kind: "paired", name: "vps", address: "100.64.0.2:4443" };
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    await expect(bridge.startSession({ prompt: "Go", model: "kestrel/large-4", effort: null })).rejects.toThrow("Choose a project on the remote server first.");
  });

  it("deduplicates helyx:state listeners between onState and active waiters", async () => {
    eventListeners.clear();
    const invokeMock = vi.mocked(invoke);
    const bridge = createTauriBridge();
    await bridge.getSnapshot();
    const seen: number[] = [];
    const off = await bridge.onState(() => seen.push(1));
    const pending = bridge.invoke<{ ok: boolean }>("todo.slow");
    await vi.waitFor(() => expect(calls.some((c) => c.command === "invoke_op")).toBe(true));
    // Only one Tauri event listener should be registered even with both onState and a waiter active.
    expect(eventListeners.get("helyx:state")?.size).toBe(1);

    const beforeSnapshots = invokeMock.mock.calls.filter(([cmd]) => cmd === "get_snapshot").length;
    raw = { ...raw, revision: 2, replies: [{ send: 1, seq: 1, kind: "custom", op: "todo.slow", result: { ok: true } }] };
    emitEvent("helyx:state", 2);
    await expect(pending).resolves.toEqual({ ok: true });
    const afterSnapshots = invokeMock.mock.calls.filter(([cmd]) => cmd === "get_snapshot").length;
    expect(afterSnapshots - beforeSnapshots).toBe(1);
    expect(seen).toHaveLength(1);
    off();
    expect(eventListeners.get("helyx:state")?.size ?? 0).toBe(0);
  });

  it("notifies onState handlers when waitFor fetches a newer revision before helyx:state arrives", async () => {
    eventListeners.clear();
    const invokeMock = vi.mocked(invoke);
    const bridge = createTauriBridge();
    raw = snapshot({ revision: 1, followed: "s1", session: session(false) });
    await bridge.getSnapshot();

    const received: string[] = [];
    const off = await bridge.onState((s) => received.push(s.followed?.model ?? ""));

    // Mutate snapshot to rev 2 BEFORE invoke triggers waitFor's refresh(), and
    // emit helyx:state(2) AFTER waitFor resolves.
    raw = {
      ...snapshot({ revision: 2, followed: "s1", session: { ...session(false), model: "kestrel/new" } }),
      replies: [{ send: 1, seq: 1, kind: "custom", op: "todo.fast", result: { ok: true } }],
    };
    await expect(bridge.invoke<{ ok: boolean }>("todo.fast")).resolves.toEqual({ ok: true });
    expect(received).toEqual(["kestrel/new"]);

    // Subsequent stale event for rev 2 is skipped and does not double-notify.
    const countBefore = invokeMock.mock.calls.filter(([cmd]) => cmd === "get_snapshot").length;
    emitEvent("helyx:state", 2);
    await Promise.resolve();
    expect(invokeMock.mock.calls.filter(([cmd]) => cmd === "get_snapshot").length).toBe(countBefore);
    expect(received).toEqual(["kestrel/new"]);
    off();
  });

  it("propagates listen failures from onState and recovers on retry", async () => {
    eventListeners.clear();
    const listenMock = vi.mocked(listen);
    const bridge = createTauriBridge();
    listenMock.mockRejectedValueOnce(new Error("tauri listen failed"));
    await expect(bridge.onState(() => {})).rejects.toThrow("tauri listen failed");
    const off = await bridge.onState(() => {});
    expect(eventListeners.get("helyx:state")?.size).toBe(1);
    off();
  });

  it("skips stale helyx:state revisions and coalesces in-flight get_snapshot calls", async () => {
    eventListeners.clear();
    const invokeMock = vi.mocked(invoke);
    const bridge = createTauriBridge();
    raw = snapshot({ revision: 5, followed: "s1", session: session(true) });
    await bridge.getSnapshot();
    const states: string[] = [];
    const off = await bridge.onState((s) => states.push(s.followed?.turn?.partial?.content[0]?.type === "text" ? s.followed.turn.partial.content[0].text : ""));

    // Stale/equal revision events must not invoke get_snapshot at all.
    const countBefore = invokeMock.mock.calls.filter(([cmd]) => cmd === "get_snapshot").length;
    emitEvent("helyx:state", 4);
    emitEvent("helyx:state", 5);
    await Promise.resolve();
    expect(invokeMock.mock.calls.filter(([cmd]) => cmd === "get_snapshot").length).toBe(countBefore);

    // Hold the first in-flight get_snapshot while revisions 7, 8, 9 arrive.
    let resolveFirst!: (snap: RawAppSnapshot) => void;
    let resolveSecond!: (snap: RawAppSnapshot) => void;
    const origImpl = invokeMock.getMockImplementation()!;
    let snapCalls = 0;
    invokeMock.mockImplementation((cmd, args, options) => {
      if (cmd !== "get_snapshot") return origImpl(cmd, args, options);
      snapCalls++;
      if (snapCalls === 1) return new Promise<RawAppSnapshot>((r) => { resolveFirst = r; });
      if (snapCalls === 2) return new Promise<RawAppSnapshot>((r) => { resolveSecond = r; });
      return Promise.resolve(raw);
    });
    try {
      emitEvent("helyx:state", 6);
      emitEvent("helyx:state", 7);
      emitEvent("helyx:state", 8);
      emitEvent("helyx:state", 9);
      expect(snapCalls).toBe(1);

      resolveFirst({
        ...snapshot({ revision: 6, followed: "s1", session: { ...session(true), partial: { id: "a1", role: "assistant", content: [{ type: "text", text: "v6" }] } } }),
      });
      await vi.waitFor(() => expect(snapCalls).toBe(2));

      // Even if an older revision somehow resolves late, it is ignored; a newer one applies.
      resolveSecond({
        ...snapshot({ revision: 9, followed: "s1", session: { ...session(true), partial: { id: "a1", role: "assistant", content: [{ type: "text", text: "v9" }] } } }),
      });
      await vi.waitFor(() => expect(states).toEqual(["v6", "v9"]));
      expect(snapCalls).toBe(2);
    } finally {
      invokeMock.mockImplementation(origImpl);
      off();
    }
  });

  it("preserves completed message object identity across streaming snapshots", () => {
    const memory = createClientMemory();
    const s1 = mapSnapshot(
      snapshot({
        revision: 1,
        followed: "s1",
        session: {
          ...session(true),
          partial: { id: "a1", role: "assistant", content: [{ type: "text", text: "hel" }] },
        },
      }),
      memory,
    );
    const s2 = mapSnapshot(
      snapshot({
        revision: 2,
        followed: "s1",
        session: {
          ...session(true),
          partial: { id: "a1", role: "assistant", content: [{ type: "text", text: "hello" }] },
        },
      }),
      memory,
    );
    expect(s2.followed!.messages).toBe(s1.followed!.messages);
    expect(s2.followed!.messages[0]).toBe(s1.followed!.messages[0]);
  });

  it("updates cached messages when a replacement snapshot modifies tool arguments or UI blocks", () => {
    const memory = createClientMemory();
    const s1 = mapSnapshot(
      snapshot({
        revision: 1,
        followed: "s1",
        session: {
          ...session(false),
          messages: [
            {
              id: "a1",
              role: "assistant",
              content: [{ type: "tool_call", id: "c1", name: "bash", arguments: { cmd: "ls" } }],
              uiBlocks: [{ kind: "plan", text: "first", steps: [{ text: "a", done: false }] }],
            },
          ],
        },
      }),
      memory,
    );
    const s2 = mapSnapshot(
      snapshot({
        revision: 2,
        followed: "s1",
        session: {
          ...session(false),
          messages: [
            {
              id: "a1",
              role: "assistant",
              content: [{ type: "tool_call", id: "c1", name: "bash", arguments: { cmd: "pwd" } }],
              uiBlocks: [{ kind: "plan", text: "first", steps: [{ text: "a", done: false }] }],
            },
          ],
        },
      }),
      memory,
    );
    expect(s2.followed!.messages[0]).not.toBe(s1.followed!.messages[0]);
    expect(s2.followed!.messages[0].content[0]).toEqual({
      type: "tool_call",
      id: "c1",
      name: "bash",
      arguments: { cmd: "pwd" },
    });

    const s3 = mapSnapshot(
      snapshot({
        revision: 3,
        followed: "s1",
        session: {
          ...session(false),
          messages: [
            {
              id: "a1",
              role: "assistant",
              content: [{ type: "tool_call", id: "c1", name: "bash", arguments: { cmd: "pwd" } }],
              uiBlocks: [{ kind: "plan", text: "second", steps: [{ text: "a", done: true }] }],
            },
          ],
        },
      }),
      memory,
    );
    expect(s3.followed!.messages[0]).not.toBe(s2.followed!.messages[0]);
    expect(s3.followed!.messages[0].ui_blocks).toEqual([
      { kind: "plan", text: "second", steps: [{ text: "a", done: true }] },
    ]);
  });
  it("aligns OP_TIMEOUT_MS with every >15 s deadline in test/fixtures/wire/bounds.json", () => {
    const bounds = JSON.parse(
      readFileSync(resolve(__dirname, "../../../../test/fixtures/wire/bounds.json"), "utf8"),
    ) as { deadlines_ms: Record<string, number> };

    const longDeadlines = Object.entries(bounds.deadlines_ms).filter(([, ms]) => ms > 15_000);
    expect(Object.keys(OP_TIMEOUT_MS).sort()).toEqual(longDeadlines.map(([op]) => op).sort());
    for (const [op, deadline] of longDeadlines) {
      expect(OP_TIMEOUT_MS[op as keyof typeof OP_TIMEOUT_MS]).toBe(deadline + OP_TIMEOUT_MARGIN_MS);
    }
  });

  it("uses extended server-aligned timeouts for long-deadline bridge calls", async () => {
    vi.useFakeTimers();
    eventListeners.clear();
    const invokeMock = vi.mocked(invoke);
    const origImpl = invokeMock.getMockImplementation()!;
    let nextSend = 0;
    invokeMock.mockImplementation(async (command, args) => {
      if (command === "get_snapshot") return raw;
      calls.push({ command, args: args as Record<string, unknown> | undefined });
      return ++nextSend;
    });
    try {
      const bridge = createTauriBridge();
      await bridge.getSnapshot();

      // checkpointsRestore has a 220 s server deadline -> 235 s client timeout.
      const restore = bridge.checkpointsRestore("s1", "t1");
      await vi.advanceTimersByTimeAsync(220_000);
      raw = { ...raw, revision: 2, replies: [{ send: 1, seq: 1, kind: "checkpoints_restore", turnId: "t1" }] };
      emitEvent("helyx:state", 2);
      await expect(restore).resolves.toBeUndefined();

      // gitCommit has a 95 s server deadline -> 110 s client timeout.
      const commit = bridge.gitCommit("/code/x", "feat: x", ["x"]);
      await vi.advanceTimersByTimeAsync(95_000);
      raw = { ...raw, revision: 3, replies: [{ send: 2, seq: 2, kind: "git_commit", sha: "abc1234" }] };
      emitEvent("helyx:state", 3);
      await expect(commit).resolves.toBe("abc1234");

      // abortTurn has a 46 s server deadline -> 61 s client timeout.
      const abort = bridge.abortTurn("s1");
      await vi.advanceTimersByTimeAsync(46_000);
      raw = { ...raw, revision: 4, outcomes: [{ send: 3, state: "ok", reason: null }] };
      emitEvent("helyx:state", 4);
      await expect(abort).resolves.toBeUndefined();

      // Exceeding the extended timeout rejects cleanly.
      const timedOut = bridge.sendMessage("s1", "why?", "aside");
      const rejection = expect(timedOut).rejects.toThrow("Timed out waiting for server reply");
      await vi.advanceTimersByTimeAsync(OP_TIMEOUT_MS["session.aside"]);
      await rejection;

      // startSession and resumeSession have no fixed server deadline: wait past 30 s until settled or disconnected.
      const resumed = bridge.resumeSession("s2");
      await vi.advanceTimersByTimeAsync(120_000);
      raw = { ...raw, revision: 5, outcomes: [{ send: 5, state: "ok", reason: null }] };
      emitEvent("helyx:state", 5);
      await expect(resumed).resolves.toBeUndefined();

      const started = bridge.startSession({ cwd: "/code/x", model: "fake/echo", prompt: "" });
      await vi.advanceTimersByTimeAsync(120_000);
      raw = { ...raw, revision: 6, connection: "disconnected" };
      emitEvent("helyx:state", 6);
      await expect(started).rejects.toThrow("Connection closed");
    } finally {
      invokeMock.mockImplementation(origImpl);
      vi.useRealTimers();
    }
  });
});

describe("Browser Preview Mode", () => {
  it("serves threads, projects, providers with effort levels, and Workspace facts", async () => {
    const state = await createMockBridge().getSnapshot();
    expect(state.threads.length).toBeGreaterThan(8);
    expect(state.projects.map((p) => p.name)).toEqual(["helyx", "ledger-api", "field-notes"]);
    expect(state.providers.some((p) => Object.values(p.model_info ?? {}).some((m) => m.efforts?.length))).toBe(true);
    expect(state.threads.every((t) => state.workspaces.threads[t.session])).toBe(true);
    expect(state.threads.some((t) => t.parent?.kind === "child")).toBe(true);
  });

  it("keeps the model, the effort, and the modes of a session", async () => {
    const bridge = createMockBridge();
    await bridge.followSession("s-replay");
    await bridge.setModel("s-replay", "kestrel/large-4", "Max");
    await bridge.setMode("s-replay", { permission: "full_access" });
    const view = (await bridge.getSnapshot()).followed!;
    expect(view).toMatchObject({ model: "kestrel/large-4", effort: "Max", modes: { permission: "full_access", interaction: "default" } });
  });

  it("gives one checkpoint for each finished turn", async () => {
    const bridge = createMockBridge();
    expect(await bridge.checkpointsList("s-checkpoints")).toHaveLength(1);
    expect(await bridge.checkpointsList("s-regions")).toHaveLength(1);
  });
});
