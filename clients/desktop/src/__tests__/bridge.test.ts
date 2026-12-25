import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { invoke } from "@tauri-apps/api/core";
import {
  FakeTunnel,
  createRecordsFeed,
  createSessionState,
  type JsonObject,
  type SessionRecord,
  type SessionFoldState,
  type TunnelEvent,
  type WireMessage,
  type WireModelInfo,
  type WireProvider,
} from "../../../shared/wire";
import {
  OP_TIMEOUT_MARGIN_MS,
  OP_TIMEOUT_MS,
  createClientMemory,
  createTauriBridge,
  createWireBridge,
  mapMenuId,
  mapWireState,
  observeWireTurn,
  type HostAdapter,
  type HostInfo,
  type WireBridgeViewInput,
} from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";
import type { StartRequest } from "../lib/types";

const tauriCalls: { command: string; args: Record<string, unknown> | undefined }[] = [];
const eventListeners = new Map<string, Set<(event: { payload: unknown }) => void>>();
let attachedChannel: { onmessage: ((ev: TunnelEvent) => void) | null } | null = null;
let attachHostInfo: HostInfo = {
  dataDir: "/tmp/helyx",
  initialCwd: "/Users/dev/code/helyx",
  activeServer: { kind: "local" },
  pairedServers: [],
};

vi.mock("@tauri-apps/api/core", () => {
  class MockChannel<T> {
    onmessage: ((msg: T) => void) | null = null;
  }
  return {
    Channel: MockChannel,
    invoke: vi.fn(async (command: string, args?: Record<string, unknown>) => {
      tauriCalls.push({ command, args });
      if (command === "tunnel_attach") {
        attachedChannel = args?.onEvent as { onmessage: ((ev: TunnelEvent) => void) | null };
        return attachHostInfo;
      }
      if (command === "get_host_info") return attachHostInfo;
      if (command === "save_large_paste") return { path: "/tmp/paste.txt", bytes: 4, reference: "" };
      return undefined;
    }),
  };
});
vi.mock("@tauri-apps/api/event", () => ({
  listen: vi.fn(async (name: string, cb: (event: { payload: unknown }) => void) => {
    const set = eventListeners.get(name) ?? new Set<(event: { payload: unknown }) => void>();
    eventListeners.set(name, set);
    set.add(cb);
    return () => {
      set.delete(cb);
    };
  }),
}));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn(async () => null) }));

const INBOX = {
  pinned: false,
  snoozed_until: null,
  settled_at: null,
  archived_at: null,
  last_read_seq: 0,
  state: "active" as const,
  unread: false,
};

const prov = (extra: Partial<WireProvider> = {}): WireProvider => ({
  id: "kestrel",
  harness: true,
  available: true,
  models: ["large-4"],
  model_info: [],
  reason: null,
  ...extra,
});

const rec = (session: string, extra: Partial<SessionRecord> = {}): SessionRecord => ({
  session,
  project: null,
  title: "",
  labels: [],
  archived: false,
  created_at: 1,
  updated_at: 1,
  cwd: "/Users/dev/code/helyx",
  model: "kestrel/large-4",
  prompt: "",
  active_at: 1,
  parent: null,
  status: "idle",
  inbox: { ...INBOX },
  ...extra,
});

const textMsg = (id: string, text: string, role: "user" | "assistant" = "assistant"): WireMessage => ({
  id,
  role,
  content: [{ type: "text", text }],
  tool_call_id: null,
  tool_name: null,
  is_error: false,
  model: null,
  usage: null,
  stop_reason: null,
  ui_blocks: [],
});

const fold = (running: boolean, extra: Partial<SessionFoldState> = {}): SessionFoldState => ({
  ...createSessionState(),
  instance_id: "inst-1",
  model: "kestrel/large-4",
  running,
  messages: [textMsg("u1", "Hello", "user")],
  queue: { steers: 1, follow_ups: 2, running: 0, held: 0, waiting: 0 },
  context: { tokens: 1000, window: 200_000, model: "kestrel/large-4", bytes: 0 },
  ...extra,
});

function viewInput(partial: Partial<WireBridgeViewInput> = {}): WireBridgeViewInput {
  const records = createRecordsFeed();
  records.rows = [
    rec("s1", { title: "Test Thread", prompt: "Hello", active_at: 1000 }),
    rec("s2", {
      project: "ledger",
      cwd: "/Users/dev/code/ledger-api/.worktrees/x",
      prompt: "Fix it",
      active_at: 900,
      status: "waiting",
      parent: { session: "s1", kind: "child" },
      inbox: { ...INBOX, pinned: true, state: "waiting" },
    }),
  ];
  return {
    wire: {
      epoch: 1,
      status: { kind: "connected", extensions: ["coding"], remote: null },
      extensions: ["coding"],
      sessions: new Map(),
      records,
      recordsLive: true,
      outstanding: [],
    },
    host: {
      dataDir: "/tmp/helyx",
      initialCwd: "/Users/dev/code/helyx",
      activeServer: { kind: "local" },
      pairedServers: [],
    },
    hasRecords: true,
    providers: [prov()],
    live: [],
    saved: [],
    worktrees: [
      { path: "/Users/dev/code/helyx", branch: "main", head: "a1", dirty: 2, ahead: 0, behind: 0 },
      { path: "/Users/dev/code/ledger-api/.worktrees/x", branch: "wt/x", head: "b2", dirty: 0, ahead: 0, behind: 0 },
    ],
    followedId: null,
    ...partial,
  };
}

function makeFakeHost(initial: Partial<HostInfo> = {}): HostAdapter {
  const info: HostInfo = {
    dataDir: "/tmp/helyx",
    initialCwd: "/Users/dev/code/helyx",
    activeServer: { kind: "local" },
    pairedServers: [],
    ...initial,
  };
  return {
    preview: true,
    getHostInfo: async () => info,
    onMenu: async () => () => {},
    connectPair: async () => ({ name: "vps", address: "100.64.0.2:4443" }),
    selectServer: async () => {},
    removePairedServer: async () => {},
    saveLargePaste: async () => "/tmp/paste.txt",
    openInFinder: async () => {},
    pickFolder: async () => null,
    pickFiles: async () => [],
  };
}

function makeWireSnapshot(over: JsonObject = {}): JsonObject {
  return {
    instance_id: "inst-1",
    seq: 1,
    messages: [{ id: "u1", role: "user", content: [{ type: "text", text: "Hello" }] }],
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
    context: { tokens: 1000, window: 200_000, model: "kestrel/large-4", bytes: 0 },
    ...over,
  };
}

interface SentReq {
  id: string;
  op: string;
  params: JsonObject;
}

function createHarness(
  handler: (req: SentReq, reply: (frame: JsonObject) => void, epoch: number) => void,
  host?: HostAdapter,
) {
  const tunnel = new FakeTunnel();
  const sent: SentReq[] = [];
  tunnel.onSend = (epoch, frames) => {
    const out: JsonObject[] = [];
    for (const raw of frames) {
      const parsed = JSON.parse(raw) as { type: string; id?: string; op?: string; params?: JsonObject };
      if (parsed.type !== "req" || !parsed.id || !parsed.op) continue;
      const req: SentReq = { id: parsed.id, op: parsed.op, params: parsed.params ?? {} };
      sent.push(req);
      handler(req, (f) => out.push(f), epoch);
    }
    if (out.length > 0) queueMicrotask(() => tunnel.emitFrames(out, epoch));
  };
  const h = host ?? makeFakeHost();
  const bridge = createWireBridge(tunnel, h);
  tunnel.connect(["coding"], null);
  return { tunnel, bridge, sent };
}

describe("mapMenuId", () => {
  it("maps native src-tauri menu ids", () => {
    const cases: [string, string | null][] = [
      ["app.settings", "settings"],
      ["file.new_thread", "new_thread"],
      ["file.attach", "attach"],
      ["edit.search_threads", "command_palette"],
      ["view.diff_drawer", "diff_drawer"],
      ["view.terminal", null],
      ["thread.aside", "side_chat"],
      ["unknown.item", null],
    ];
    for (const [id, expected] of cases) expect(mapMenuId(id), id).toBe(expected);
  });
});

describe("mapWireState", () => {
  it("normalizes raw wire diff ui_blocks with signed string lines", () => {
    const sessions = new Map<string, SessionFoldState>([
      [
        "s1",
        fold(false, {
          messages: [
            {
              ...textMsg("r1", "ok"),
              role: "tool_result",
              tool_call_id: "c1",
              tool_name: "edit",
              ui_blocks: [
                {
                  kind: "diff",
                  text: "--- a/f.ex\n+++ b/f.ex\n@@ -1,1 +1,2 @@\n-old\n+new1\n+new2\n",
                  path: "f.ex",
                  added: 2,
                  removed: 1,
                  hunks: [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 2, lines: ["-old", "+new1", "+new2"] }],
                },
              ],
            },
          ],
        }),
      ],
    ]);
    const input = viewInput({ followedId: "s1" });
    input.wire = { ...input.wire, sessions };
    const block = mapWireState(input, createClientMemory()).followed?.messages[0].ui_blocks?.[0];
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
    const state = mapWireState(viewInput(), createClientMemory(["/Users/dev/notes"]));
    expect(state.server).toEqual({ kind: "connected", remote: null });
    expect(state.threads[0]).toMatchObject({ session: "s1", title: "Test Thread", parent: null, status: "idle" });
    expect(state.threads[1]).toMatchObject({
      title: "Fix it",
      status: "waiting",
      parent: { session: "s1", kind: "child" },
      inbox: { pinned: true, state: "waiting" },
    });
    expect(state.workspaces.threads.s1).toEqual({ cwd: "/Users/dev/code/helyx", branch: "main", worktree: false, dirty: 2 });
    expect(state.workspaces.threads.s2).toMatchObject({ branch: "wt/x", worktree: true });
    expect(state.projects).toEqual([
      { id: "/Users/dev/code/helyx", name: "helyx" },
      { id: "/Users/dev/notes", name: "notes" },
      { id: "ledger", name: "ledger" },
    ]);

    const fallback = mapWireState(
      viewInput({
        hasRecords: false,
        live: [
          { id: "l1", instance_id: "i1", cwd: "/a", model: "m", running: true },
          { id: "l2", instance_id: "i2", cwd: null, model: "m", running: false },
        ],
        saved: [
          { id: "l1", cwd: "/a", model: "m", mtime: 5, prompt: "dup" },
          { id: "v1", cwd: null, model: "m", mtime: 7, prompt: "Saved" },
        ],
      }),
      createClientMemory(),
    );
    expect(fallback.threads.map((t) => [t.session, t.status, t.title, t.project])).toEqual([
      ["l1", "running", "l1", "/a"],
      ["l2", "idle", "l2", null],
      ["v1", "stopped", "Saved", null],
    ]);
  });

  it("maps provider metadata, billing normalization, legacy flags, reason, and hidden provider filtering", () => {
    const mi = (over: Partial<WireModelInfo> & { id: string }): WireModelInfo => ({
      display_name: over.id,
      billing: "unknown",
      context_window: null,
      effort_levels: [],
      default_effort: null,
      legacy: false,
      ...over,
    });
    const state = mapWireState(
      viewInput({
        providers: [
          prov({ id: "fake", models: ["echo"] }),
          prov({
            id: "claude-code",
            harness: true,
            models: ["m1", "m2"],
            model_info: [
              mi({ id: "m1", display_name: "Model 1", billing: "unknown", context_window: 400_000, effort_levels: ["low", "high"], default_effort: "low" }),
              mi({ id: "m2", display_name: "Model 2", billing: "unknown", legacy: true }),
            ],
          }),
          prov({ id: "openai", harness: false, models: ["m1"], model_info: [mi({ id: "m1", billing: "api" })] }),
          prov({ id: "plan", harness: true, models: ["m1"], model_info: [mi({ id: "m1", billing: "subscription" })] }),
          prov({ id: "antigravity", available: false, models: [], reason: "unauthenticated" }),
        ],
      }),
      createClientMemory(),
    );
    expect(state.providers.map((p) => p.id)).toEqual(["claude-code", "openai", "plan", "antigravity"]);
    expect(state.providers[0].model_info?.m1).toEqual({
      name: "Model 1",
      context_window: 400_000,
      efforts: ["low", "high"],
      default_effort: "low",
      legacy: false,
    });
    expect(state.providers[0].model_info?.m2?.legacy).toBe(true);
    expect(state.providers.map((p) => [p.id, p.billing])).toEqual([
      ["claude-code", "Managed by provider"],
      ["openai", "Pay per token"],
      ["plan", "Subscription"],
      ["antigravity", undefined],
    ]);
    expect(state.providers[3].reason).toBe("unauthenticated");
  });

  it("maps followed session timing, modes, message identity cache, and remote isolation", () => {
    const memory = createClientMemory(["/Users/dev/local-folder"]);
    const s = fold(true, { permission_mode: "full_access", interaction_mode: "plan" });
    observeWireTurn("s1", s, memory, 10_000);

    const input1 = viewInput({ followedId: "s1" });
    input1.wire = { ...input1.wire, sessions: new Map([["s1", s]]) };
    const mapped1 = mapWireState(input1, memory, 14_000).followed!;
    expect(mapped1.turn).toMatchObject({ partial: null, elapsed_ms: 4_000 });
    expect(mapped1.modes).toEqual({ permission: "full_access", interaction: "plan" });

    // Re-mapping with identical message object reference preserves mapped identity.
    const s2 = { ...s, partial: textMsg("a1", "streaming...") };
    const input2 = viewInput({ followedId: "s1" });
    input2.wire = { ...input2.wire, sessions: new Map([["s1", s2]]) };
    const mapped2 = mapWireState(input2, memory, 15_000).followed!;
    expect(mapped2.messages).toBe(mapped1.messages);
    expect(mapped2.messages[0]).toBe(mapped1.messages[0]);

    // Turn completion records duration.
    const doneFold = { ...s, running: false };
    observeWireTurn("s1", doneFold, memory, 52_000);
    const input3 = viewInput({ followedId: "s1" });
    input3.wire = { ...input3.wire, sessions: new Map([["s1", doneFold]]) };
    expect(mapWireState(input3, memory, 53_000).followed!.durations).toEqual({ u1: 42_000 });

    // Paired remote server omits local folders and local log_path.
    const remoteInput = viewInput({
      host: {
        dataDir: "/tmp/helyx",
        initialCwd: "/Users/dev/local-only",
        activeServer: { kind: "paired", name: "vps", address: "100.64.0.2:4443" },
        pairedServers: [{ name: "vps", address: "100.64.0.2:4443" }],
      },
    });
    remoteInput.wire = { ...remoteInput.wire, status: { kind: "error", reason: "offline" } };
    const remote = mapWireState(remoteInput, memory);
    expect(remote.workspaces.initial).toBeNull();
    expect(remote.projects.map((p) => p.id)).not.toContain("/Users/dev/local-only");
    expect(remote.projects.map((p) => p.id)).not.toContain("/Users/dev/local-folder");
    expect(remote.server).toEqual({ kind: "error", reason: "offline", log_path: null });
  });
});

describe("createWireBridge", () => {
  it("dispatches session, git, checkpoint, pairing, and custom ops over WireClient", async () => {
    const { bridge, sent } = createHarness((req, reply) => {
      const ok = (result: JsonObject = {}) => reply({ type: "res", id: req.id, ok: true, result });
      switch (req.op) {
        case "records.subscribe":
          ok({
            records: [
              {
                session: "s-stopped",
                project: null,
                title: "Stopped",
                labels: [],
                archived: false,
                created_at: 1,
                updated_at: 1,
                cwd: "/code/x",
                model: "kestrel/large-4",
                prompt: "Stopped",
                active_at: 1,
                parent: null,
                status: "stopped",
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
          });
          break;
        case "providers.list":
          ok({ providers: [] });
          break;
        case "sessions.saved":
          ok({ items: [], next: null });
          break;
        case "worktrees.list":
          ok({ worktrees: [] });
          break;
        case "subscribe":
          ok({
            sub: "sub-1",
            snapshot: makeWireSnapshot({
              asks: [
                {
                  ask_id: "a1",
                  call_id: "c1",
                  tool: "bash",
                  request: { kind: "approval", text: "", tool: "bash", provider: null, arguments: "ls" },
                },
                {
                  ask_id: "a2",
                  call_id: "c2",
                  tool: "question",
                  request: { kind: "form", text: "", questions: [] },
                },
              ],
            }),
          });
          break;
        case "start":
          ok({ session: "s-new" });
          break;
        case "resume":
          ok({ session: String(req.params.id ?? "") });
          break;
        case "session.aside":
          ok({ text: "Short answer" });
          break;
        case "session.handoff":
          ok({ prompt: "Continue", source_session: "s1" });
          break;
        case "git.diff":
          ok({ diff: "d", truncated: false, files: [] });
          break;
        case "git.commit":
          ok({ sha: "4be1d07" });
          break;
        case "git.push":
          ok({ output: "pushed" });
          break;
        case "checkpoints.list":
          ok({ checkpoints: [{ turn_id: "t1", ref: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", created_at: 5 }] });
          break;
        case "session.organize":
          ok({
            record: {
              session: String(req.params.session ?? "s1"),
              project: null,
              title: "Test",
              labels: [],
              archived: false,
              created_at: 1,
              updated_at: 1,
              cwd: "/code/x",
              model: "kestrel/large-4",
              prompt: "Test",
              active_at: 1,
              parent: null,
              status: "idle",
              pinned: false,
              snoozed_until: typeof req.params.snoozed_until === "number" ? req.params.snoozed_until : null,
              settled_at: null,
              archived_at: null,
              last_read_seq: 0,
              inbox: "active",
              unread: false,
            },
          });
          break;
        case "checkpoints.diff":
          ok({ diff: "cd", truncated: false });
          break;
        case "checkpoints.restore":
          ok({ restored: true, turn_id: "t1" });
          break;
        case "sessions.search":
          ok({ items: [] });
          break;
        case "pair.create":
          ok({ link: "helyx-pair:1:abc", expires_ms: 600_000 });
          break;
        case "pair.list":
          ok({ peers: [{ kind: "client", name: "phone", created_at: 10, connected: true }] });
          break;
        case "todo.add":
          ok({ item_id: 4 });
          break;
        case "todo.fail":
          reply({ type: "res", id: req.id, ok: false, error: { code: "todo_list_full", text: "100 items: no more" } });
          break;
        default:
          ok();
      }
    });

    await vi.waitFor(() => expect(sent.some((r) => r.op === "records.subscribe")).toBe(true));

    await bridge.followSession("s1");
    await vi.waitFor(() => expect(sent.some((r) => r.op === "subscribe" && r.params.session === "s1")).toBe(true));
    // Stopped session triggers resume before subscribe.
    await bridge.followSession("s-stopped");
    expect(sent.some((r) => r.op === "resume" && r.params.id === "s-stopped")).toBe(true);
    await bridge.followSession("s1");
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).followed?.asks).toHaveLength(2));

    await bridge.answerAsk("s1", "a1", { decision: "allow" });
    await bridge.answerAsk("s1", "a1", null);
    await bridge.answerAsk("s1", "a2", null);
    const answers = sent.filter((r) => r.op === "answer").map((r) => r.params);
    expect(answers).toEqual([
      { session: "s1", ask_id: "a1", answer: { decision: "allow" } },
      { session: "s1", ask_id: "a1", answer: { decision: "deny" } },
      { session: "s1", ask_id: "a2", answer: { cancelled: true } },
    ]);

    await expect(bridge.sendMessage("s1", "Hi", "steer")).resolves.toEqual({ kind: "queued" });
    await expect(bridge.sendMessage("s1", "Why?", "aside")).resolves.toEqual({ kind: "aside", answer: "Short answer" });
    await expect(bridge.sendMessage("s1", "  ", "handoff")).resolves.toEqual({
      kind: "handoff",
      prompt: "Continue",
      source_session: "s1",
    });
    expect(sent.find((r) => r.op === "session.handoff")?.params).toEqual({ session: "s1" });

    await bridge.setModel("s1", "kestrel/large-4", "High");
    await bridge.setMode("s1", { permission: "full_access", interaction: "build" });
    expect(sent.find((r) => r.op === "set_mode")?.params).toEqual({
      session: "s1",
      permission_mode: "full_access",
      interaction_mode: "default",
    });
    expect((await bridge.getSnapshot()).followed).toMatchObject({
      effort: "High",
      modes: { permission: "full_access", interaction: "default" },
    });

    await bridge.organizeSession("s1", { action: "snooze", until: 99 });
    expect(sent.find((r) => r.op === "session.organize")?.params).toEqual({
      session: "s1",
      action: "snooze",
      snoozed_until: 99,
    });

    await expect(bridge.gitDiff("/code/x", "branch")).resolves.toEqual({ diff: "d", truncated: false, files: [] });
    await expect(bridge.gitCommit("/code/x", "feat: x", ["x"])).resolves.toBe("4be1d07");
    await expect(bridge.gitPush("/code/x")).resolves.toBe("pushed");
    await expect(bridge.checkpointsList("s1")).resolves.toEqual([
      { turn_id: "t1", ref_name: "refs/helyx/checkpoints/s1/t1", sha: "9f2c41a", created_at: 5 },
    ]);
    await expect(bridge.checkpointsDiff("s1", "t1")).resolves.toEqual({ diff: "cd", truncated: false });
    await expect(bridge.checkpointsRestore("s1", "t1")).resolves.toBeUndefined();
    await expect(bridge.searchSessions("race")).resolves.toEqual([]);
    await expect(bridge.pairCreate("phone")).resolves.toEqual({ link: "helyx-pair:1:abc", expires_ms: 600_000 });
    await expect(bridge.pairList()).resolves.toEqual([{ kind: "client", name: "phone", created_at: 10, connected: true }]);
    await expect(bridge.pairRevoke("client", "phone")).resolves.toBeUndefined();

    // Custom invoke + error mapping + invokeOp validation.
    await expect(bridge.invoke<{ item_id: number }>("todo.add", { title: "milk" })).resolves.toEqual({ item_id: 4 });
    const err = await bridge.invoke("todo.fail").catch((e: unknown) => e);
    expect(err).toBeInstanceOf(InvokeError);
    expect(err).toMatchObject({ code: "todo_list_full", message: "100 items: no more" });
    await expect(bridge.invokeOp("todo.add", { title: "eggs" })).resolves.toBe(1);
    await expect(bridge.invokeOp("todo bad")).rejects.toThrow();
    await expect(bridge.invokeOp("subscribe")).rejects.toThrow();
    await expect(bridge.invokeOp("todo.bad", { n: 1n })).rejects.toThrow();

    // Start session with worktree, and reject worktree without cwd.
    const startReq: StartRequest = {
      prompt: "Go",
      model: "kestrel/large-4",
      effort: "High",
      modes: { permission: "auto", interaction: "build" },
      cwd: "/code/x",
      worktree: { base: " main " },
    };
    await expect(bridge.startSession(startReq)).resolves.toEqual({ session: "s-new" });
    expect(sent.find((r) => r.op === "start")?.params).toMatchObject({
      cwd: "/code/x",
      model: "kestrel/large-4",
      permission_mode: "auto",
      interaction_mode: "default",
      effort: "High",
      worktree: { base: "main" },
    });
    await expect(bridge.startSession({ prompt: "Go", model: "kestrel/large-4", worktree: { base: null } })).rejects.toThrow(
      /worktree needs a folder/,
    );
  });

  it("falls back to sessions.live when records.subscribe returns unknown_op", async () => {
    const { bridge } = createHarness((req, reply) => {
      if (req.op === "records.subscribe") {
        reply({ type: "res", id: req.id, ok: false, error: { code: "unknown_op", text: "no hub" } });
      } else if (req.op === "sessions.live") {
        reply({
          type: "res",
          id: req.id,
          ok: true,
          result: { sessions: [{ id: "live-1", instance_id: "i1", cwd: "/r", model: "m", status: "running" }] },
        });
      } else if (req.op === "providers.list") {
        reply({ type: "res", id: req.id, ok: true, result: { providers: [] } });
      } else if (req.op === "sessions.saved") {
        reply({ type: "res", id: req.id, ok: true, result: { items: [], next: null } });
      } else {
        reply({ type: "res", id: req.id, ok: true, result: {} });
      }
    });
    await vi.waitFor(async () => {
      const snap = await bridge.getSnapshot();
      expect(snap.threads.map((t) => t.session)).toEqual(["live-1"]);
    });
  });

  it("preserves threads and providers across reconnect and never leaks local paths on server switch", async () => {
    let hostListener: ((info: HostInfo) => void) | null = null;
    const emitHostInfo = (info: HostInfo) => hostListener?.(info);
    let activeServer: HostInfo["activeServer"] = { kind: "local" };
    const hostInfo = (): HostInfo => ({
      dataDir: "/tmp/helyx",
      initialCwd: "/Users/dev/private-local",
      activeServer,
      pairedServers: [{ name: "vps", address: "100.64.0.2:4443" }],
    });
    const host: HostAdapter = {
      ...makeFakeHost(),
      getHostInfo: async () => hostInfo(),
      onHostInfo: (cb) => {
        hostListener = cb;
        return () => {
          hostListener = null;
        };
      },
      selectServer: async (target) => {
        activeServer = target.kind === "local" ? { kind: "local" } : { kind: "paired", name: "vps", address: "100.64.0.2:4443" };
        hostListener?.(hostInfo());
        tunnel.emitStatus({ kind: "starting" }, tunnel.epoch + 1);
        tunnel.connect(["coding"], activeServer.kind === "paired" ? activeServer.address : null);
      },
    };

    const worktreeCallsByEpoch = new Map<number, string[]>();
    const makeWireRec = (session: string, cwd: string): JsonObject => ({
      session,
      project: null,
      title: session,
      labels: [],
      archived: false,
      created_at: 1,
      updated_at: 1,
      cwd,
      model: "kestrel/large-4",
      prompt: session,
      active_at: 1,
      parent: null,
      status: "idle",
      pinned: false,
      snoozed_until: null,
      settled_at: null,
      archived_at: null,
      last_read_seq: 0,
      inbox: "active",
      unread: false,
    });

    const { tunnel, bridge } = createHarness((req, reply, epoch) => {
      const ok = (result: JsonObject = {}) => reply({ type: "res", id: req.id, ok: true, result });
      if (req.op === "records.subscribe") {
        const rows = epoch <= 2 ? [makeWireRec("local-1", "/Users/dev/secret-repo")] : [makeWireRec("remote-1", "/srv/remote-repo")];
        ok({ records: rows, more: false });
      } else if (req.op === "providers.list") {
        ok({ providers: [{ id: "kestrel", kind: "api", available: true, models: ["large-4"] }] });
      } else if (req.op === "sessions.saved") {
        ok({ items: [], next: null });
      } else if (req.op === "worktrees.list") {
        const list = worktreeCallsByEpoch.get(epoch) ?? [];
        list.push(String(req.params.cwd));
        worktreeCallsByEpoch.set(epoch, list);
        ok({ worktrees: [] });
      } else {
        ok();
      }
    }, host);

    await vi.waitFor(async () => {
      const s = await bridge.getSnapshot();
      expect(s.threads.map((t) => t.session)).toEqual(["local-1"]);
      expect(s.providers.map((p) => p.id)).toEqual(["kestrel"]);
    });

    // Reconnect on same server preserves threads and providers without flashing empty.
    const counts: [number, number][] = [];
    const off = await bridge.onState((s) => counts.push([s.threads.length, s.providers.length]));
    tunnel.emitStatus({ kind: "reconnecting" });
    tunnel.connect(["coding"], null);
    await vi.waitFor(() => expect(worktreeCallsByEpoch.get(2)?.length ?? 0).toBeGreaterThan(0));
    off();
    expect(counts.every(([t, p]) => t === 1 && p === 1)).toBe(true);

    // Switch to paired remote server: remote epoch must never receive local paths,
    // even when switching back to local while the old remote epoch is still connected.
    await bridge.selectServer({ kind: "paired", name: "vps" });
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).threads.map((t) => t.session)).toEqual(["remote-1"]));
    await vi.waitFor(() => {
      const remoteCwds = [...worktreeCallsByEpoch.entries()].filter(([ep]) => ep >= 3).flatMap(([, cwds]) => cwds);
      expect(remoteCwds).toEqual(["/srv/remote-repo"]);
    });

    // Switch back from paired -> local: host info updates before the old remote epoch closes
    // (including unsubscribing a followed session) and must not probe local initialCwd on the remote epoch.
    const remoteEpochBeforeBack = tunnel.epoch;
    await bridge.followSession("remote-1");
    activeServer = { kind: "local" };
    emitHostInfo(hostInfo());
    expect(worktreeCallsByEpoch.get(remoteEpochBeforeBack)).toEqual(["/srv/remote-repo"]);

    // Delayed host refresh (with bracketed IPv6 address vs unbracketed tunnel remote)
    // after a remote epoch already connected must not leak local paths, send the old local
    // followed session ID on `starting`, or wipe the remote server's providers.
    let delayedServer: HostInfo["activeServer"] = { kind: "local" };
    let delayedHostListener: ((info: HostInfo) => void) | null = null;
    const emitDelayedHost = (info: HostInfo) => delayedHostListener?.(info);
    const delayedHost: HostAdapter = {
      ...makeFakeHost({ activeServer: { kind: "local" }, initialCwd: "/local/private" }),
      getHostInfo: async () => ({
        dataDir: "/tmp/helyx",
        initialCwd: "/local/private",
        activeServer: delayedServer,
        pairedServers: [{ name: "vps", address: "[fd7a::1]:4443" }],
      }),
      onHostInfo: (cb) => {
        delayedHostListener = cb;
        return () => {
          delayedHostListener = null;
        };
      },
      selectServer: async () => {
        delayedServer = { kind: "paired", name: "vps", address: "[fd7a::1]:4443" };
        // `starting` arrives BEFORE host metadata refreshes; then remote connects with unbracketed IPv6.
        delayedTunnel.emitStatus({ kind: "starting" }, delayedTunnel.epoch + 1);
        delayedTunnel.connect(["coding"], "fd7a::1:4443");
        await new Promise((r) => setTimeout(r, 15));
      },
    };
    const delayedRemoteCwds: string[] = [];
    const delayedRemoteSubscribes: string[] = [];
    const { tunnel: delayedTunnel, bridge: delayedBridge } = createHarness((req, reply, ep) => {
      const ok = (result: JsonObject = {}) => reply({ type: "res", id: req.id, ok: true, result });
      if (req.op === "records.subscribe") ok({ records: [], more: false });
      else if (req.op === "providers.list") ok({ providers: [{ id: "remote-prov", kind: "api", available: true, models: ["m"] }] });
      else if (req.op === "sessions.saved") ok({ items: [], next: null });
      else if (req.op === "subscribe") {
        if (ep >= 2) delayedRemoteSubscribes.push(String(req.params.session));
        ok({ sub: `sub-${ep}`, snapshot: makeWireSnapshot() });
      } else if (req.op === "worktrees.list") {
        if (ep >= 2) delayedRemoteCwds.push(String(req.params.cwd));
        ok({ worktrees: [] });
      } else ok();
    }, delayedHost);
    await vi.waitFor(async () => expect((await delayedBridge.getSnapshot()).server).toEqual({ kind: "connected", remote: null }));
    await delayedBridge.followSession("local-secret-session");
    await vi.waitFor(async () => expect((await delayedBridge.getSnapshot()).followed?.session).toBe("local-secret-session"));
    // Switch with delayed host refresh: old session must not subscribe on remote, IPv6 matches, providers kept.
    await delayedBridge.selectServer({ kind: "paired", name: "vps" });
    await vi.waitFor(async () => expect((await delayedBridge.getSnapshot()).providers.map((p) => p.id)).toEqual(["remote-prov"]));
    expect(delayedRemoteCwds).toEqual([]);
    expect(delayedRemoteSubscribes).toEqual([]);

    // Host info arriving between `starting` and `connected` on the same epoch must NOT pause worktrees.
    const nextEp = delayedTunnel.epoch + 1;
    delayedTunnel.emitStatus({ kind: "starting" }, nextEp);
    delayedServer = { kind: "local" };
    emitDelayedHost({
      dataDir: "/tmp/helyx",
      initialCwd: "/local/private",
      activeServer: delayedServer,
      pairedServers: [],
    });
    delayedTunnel.emitStatus({ kind: "connected", extensions: ["coding"], remote: null }, nextEp);
    await vi.waitFor(() => expect(delayedRemoteCwds).toContain("/local/private"));
  });

  it("bounds background worktree probes, reserves slots for bootstrap and user prompts, and retries busy folders", async () => {
    let inFlightWt = 0;
    let maxInFlightWt = 0;
    let failFirstBusy = true;
    const completedCwds = new Set<string>();
    const makeWireRec = (i: number): JsonObject => ({
      session: `s-${i}`,
      project: null,
      title: `T${i}`,
      labels: [],
      archived: false,
      created_at: 1,
      updated_at: 1,
      cwd: `/repo/folder-${i}`,
      model: "kestrel/large-4",
      prompt: `T${i}`,
      active_at: i,
      parent: null,
      status: "idle",
      pinned: false,
      snoozed_until: null,
      settled_at: null,
      archived_at: null,
      last_read_seq: 0,
      inbox: "active",
      unread: false,
    });

    const { tunnel, bridge } = createHarness((req, reply, epoch) => {
      const ok = (result: JsonObject = {}) => reply({ type: "res", id: req.id, ok: true, result });
      if (req.op === "records.subscribe") {
        ok({ records: Array.from({ length: 24 }, (_, i) => makeWireRec(i)), more: false });
      } else if (req.op === "providers.list") {
        ok({ providers: [{ id: "kestrel", kind: "api", available: true, models: ["large-4"] }] });
      } else if (req.op === "sessions.saved") {
        ok({ items: [], next: null });
      } else if (req.op === "worktrees.list") {
        const cwd = String(req.params.cwd);
        inFlightWt++;
        maxInFlightWt = Math.max(maxInFlightWt, inFlightWt);
        setTimeout(() => {
          inFlightWt--;
          if (failFirstBusy && cwd === "/repo/folder-0") {
            failFirstBusy = false;
            tunnel.emitFrames([{ type: "res", id: req.id, ok: false, error: { code: "busy", text: "busy" } }], epoch);
          } else {
            completedCwds.add(cwd);
            tunnel.emitFrames(
              [{ type: "res", id: req.id, ok: true, result: { worktrees: [{ path: cwd, branch: "main", head: "a1", dirty: 0, ahead: 0, behind: 0 }] } }],
              epoch,
            );
          }
        }, 5);
      } else {
        ok();
      }
    });

    await vi.waitFor(async () => expect((await bridge.getSnapshot()).providers.map((p) => p.id)).toEqual(["kestrel"]));
    // User prompt succeeds while background worktree probes are draining.
    await expect(bridge.sendMessage("s-0", "hello", "prompt")).resolves.toEqual({ kind: "queued" });
    await vi.waitFor(() => expect(completedCwds.size).toBe(25), { timeout: 5_000 });
    expect(maxInFlightWt).toBeLessThanOrEqual(2);

    // Timeout errors are not retried in a loop, and persistent busy errors respect
    // per-folder backoff even when unrelated wire events arrive immediately.
    vi.useFakeTimers();
    try {
      const attempts = new Map<string, number>();
      const { tunnel: retryTunnel } = createHarness((req, reply) => {
        const ok = (result: JsonObject = {}) => reply({ type: "res", id: req.id, ok: true, result });
        if (req.op === "records.subscribe") {
          ok({ records: [makeWireRec(0), makeWireRec(1)], more: false });
        } else if (req.op === "providers.list") ok({ providers: [] });
        else if (req.op === "sessions.saved") ok({ items: [], next: null });
        else if (req.op === "worktrees.list") {
          const cwd = String(req.params.cwd);
          attempts.set(cwd, (attempts.get(cwd) ?? 0) + 1);
          if (cwd === "/repo/folder-0") {
            reply({ type: "res", id: req.id, ok: false, error: { code: "timeout", text: "timed out" } });
          } else if (cwd === "/repo/folder-1") {
            reply({ type: "res", id: req.id, ok: false, error: { code: "busy", text: "busy" } });
          } else {
            ok({ worktrees: [] });
          }
        } else ok();
      });
      await vi.advanceTimersByTimeAsync(5);
      // Unrelated wire events within 10 ms must NOT bypass the 100 ms backoff window.
      for (let i = 0; i < 5; i++) {
        retryTunnel.emitFrames([{ type: "record", change: { kind: "changed", record: makeWireRec(0) } }]);
      }
      await vi.advanceTimersByTimeAsync(50);
      expect(attempts.get("/repo/folder-1")).toBe(1);

      await vi.advanceTimersByTimeAsync(10_000);
      expect(attempts.get("/repo/folder-0")).toBe(1);
      expect(attempts.get("/repo/folder-1")).toBe(4); // 1 initial + 3 bounded retries
    } finally {
      vi.useRealTimers();
    }
  });

  it("ignores a late resume in followSession when the user switched to another session", async () => {
    let resolveResume: (() => void) | null = null;
    const { tunnel, bridge, sent } = createHarness((req, reply, epoch) => {
      const ok = (result: JsonObject = {}) => reply({ type: "res", id: req.id, ok: true, result });
      if (req.op === "records.subscribe") {
        ok({
          records: [
            {
              session: "s-stopped",
              project: null,
              title: "Stopped",
              labels: [],
              archived: false,
              created_at: 1,
              updated_at: 1,
              cwd: "/code/x",
              model: "kestrel/large-4",
              prompt: "Stopped",
              active_at: 1,
              parent: null,
              status: "stopped",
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
        });
      } else if (req.op === "resume") {
        resolveResume = () => tunnel.emitFrames([{ type: "res", id: req.id, ok: true, result: { session: "s-stopped" } }], epoch);
      } else if (req.op === "subscribe") {
        ok({ sub: `sub-${req.params.session}`, snapshot: makeWireSnapshot() });
      } else if (req.op === "providers.list") {
        ok({ providers: [] });
      } else if (req.op === "sessions.saved") {
        ok({ items: [], next: null });
      } else if (req.op === "worktrees.list") {
        ok({ worktrees: [] });
      } else {
        ok();
      }
    });

    await vi.waitFor(async () => expect((await bridge.getSnapshot()).threads.map((t) => t.session)).toEqual(["s-stopped"]));
    const slowFollow = bridge.followSession("s-stopped");
    await vi.waitFor(() => expect(resolveResume).not.toBeNull());

    // User clicks live session B before A finishes resuming.
    await bridge.followSession("s-live");
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).followed?.session).toBe("s-live"));

    // Late resume resolves — bridge must stay on s-live and never subscribe to s-stopped.
    resolveResume!();
    await slowFollow;
    expect((await bridge.getSnapshot()).followed?.session).toBe("s-live");
    expect(sent.filter((r) => r.op === "subscribe").map((r) => r.params.session)).toEqual(["s-live"]);
  });

  it("aligns OP_TIMEOUT_MS with test/fixtures/wire/bounds.json and enforces timeouts on typed requests", async () => {
    const bounds = JSON.parse(readFileSync(resolve(__dirname, "../../../../test/fixtures/wire/bounds.json"), "utf8")) as {
      deadlines_ms: Record<string, number>;
    };
    const longDeadlines = Object.entries(bounds.deadlines_ms).filter(([, ms]) => ms > 15_000);
    expect(Object.keys(OP_TIMEOUT_MS).sort()).toEqual(longDeadlines.map(([op]) => op).sort());
    for (const [op, deadline] of longDeadlines) {
      expect(OP_TIMEOUT_MS[op as keyof typeof OP_TIMEOUT_MS], op).toBe(deadline + OP_TIMEOUT_MARGIN_MS);
    }

    vi.useFakeTimers();
    try {
      const { tunnel, bridge } = createHarness((req, reply) => {
        if (req.op === "records.subscribe") reply({ type: "res", id: req.id, ok: true, result: { records: [], more: false } });
        else if (req.op === "providers.list") reply({ type: "res", id: req.id, ok: true, result: { providers: [] } });
        else if (req.op === "sessions.saved") reply({ type: "res", id: req.id, ok: true, result: { items: [], next: null } });
        else if (req.op === "worktrees.list") reply({ type: "res", id: req.id, ok: true, result: { worktrees: [] } });
        // Leave git.push and resume unanswered.
      });
      await vi.advanceTimersByTimeAsync(10);

      // Bounded typed op (git.push) times out locally at OP_TIMEOUT_MS["git.push"].
      const pushRejection = expect(bridge.gitPush("/code/x")).rejects.toThrow(/timed out locally/);
      await vi.advanceTimersByTimeAsync(OP_TIMEOUT_MS["git.push"]);
      await pushRejection;

      // Unbounded op (resume) stays pending past 120s and only fails if the connection drops.
      let resumeSettled = false;
      const resumePromise = bridge.resumeSession("s1").finally(() => {
        resumeSettled = true;
      });
      await vi.advanceTimersByTimeAsync(120_000);
      expect(resumeSettled).toBe(false);
      tunnel.emitStatus({ kind: "closed", code: 1006, will_reconnect: false });
      await expect(resumePromise).rejects.toThrow();
    } finally {
      vi.useRealTimers();
    }
  });
});

describe("createTauriBridge", () => {
  it("attaches Channel<TunnelEvent>, forwards frames, surfaces tunnel_send errors, and handles host/menu events", async () => {
    tauriCalls.length = 0;
    eventListeners.clear();
    attachedChannel = null;
    attachHostInfo = {
      dataDir: "/tmp/helyx",
      initialCwd: "/Users/dev/code/helyx",
      activeServer: { kind: "local" },
      pairedServers: [],
    };

    const bridge = createTauriBridge();
    await vi.waitFor(() => expect(attachedChannel).not.toBeNull());
    attachedChannel!.onmessage?.({
      kind: "status",
      epoch: 1,
      status: { kind: "connected", extensions: ["coding"], remote: null },
    });

    await vi.waitFor(() => expect(tauriCalls.some((c) => c.command === "tunnel_send")).toBe(true));
    const snap = await bridge.getSnapshot();
    expect(snap.server).toEqual({ kind: "connected", remote: null });
    expect(snap.workspaces.initial).toBe("/Users/dev/code/helyx");

    const menus: string[] = [];
    const offMenu = await bridge.onMenu((id) => menus.push(id));
    for (const cb of eventListeners.get("helyx:menu") ?? []) cb({ payload: "file.attach" });
    expect(menus).toEqual(["attach"]);
    offMenu();

    // Transport failure on tunnel_send rejects pending requests instead of hanging forever
    // and surfaces the IPC error on server status.
    vi.mocked(invoke).mockRejectedValueOnce(new Error("ipc send failed"));
    await expect(bridge.gitPush("/code/x")).rejects.toThrow();
    expect((await bridge.getSnapshot()).server).toMatchObject({ kind: "error", reason: "ipc send failed" });

    // If tunnel_attach fails, getHostInfo falls back to get_host_info and surfaces an error
    // status instead of leaving the app permanently stuck at `starting`.
    vi.mocked(invoke).mockRejectedValueOnce(new Error("attach failed"));
    const fallbackBridge = createTauriBridge();
    await expect(fallbackBridge.getSnapshot()).resolves.toMatchObject({
      active_server: { kind: "local" },
      server: { kind: "error", reason: "attach failed" },
    });
  });
});

describe("Browser Preview Mode", () => {
  it("runs over FakeTunnel + WireClient, answers asks, snoozes, switches servers, and lists checkpoints", async () => {
    const bridge = createMockBridge();
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).threads.length).toBeGreaterThanOrEqual(2));
    const state = await bridge.getSnapshot();
    expect(state.providers.some((p) => Object.values(p.model_info ?? {}).some((m) => m.efforts?.length))).toBe(true);

    // Answering the seeded approval on s-preview-2 must succeed without a protocol break.
    await bridge.followSession("s-preview-2");
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).followed?.asks).toHaveLength(1));
    await bridge.answerAsk("s-preview-2", "ask-1", { decision: "allow" });
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).followed?.asks).toHaveLength(0));

    // Snooze and unsnooze update inbox.snoozed_until.
    await bridge.organizeSession("s-preview-1", { action: "snooze", until: 999_999 });
    await vi.waitFor(async () =>
      expect((await bridge.getSnapshot()).threads.find((t) => t.session === "s-preview-1")?.inbox.snoozed_until).toBe(999_999),
    );
    await bridge.organizeSession("s-preview-1", { action: "unsnooze" });
    await vi.waitFor(async () =>
      expect((await bridge.getSnapshot()).threads.find((t) => t.session === "s-preview-1")?.inbox.snoozed_until).toBeNull(),
    );

    await bridge.followSession("s-preview-1");
    await vi.waitFor(async () => expect((await bridge.getSnapshot()).followed?.session).toBe("s-preview-1"));
    await bridge.setModel("s-preview-1", "anthropic/claude-opus-4-6", "high");
    await bridge.setMode("s-preview-1", { permission: "full_access" });
    await vi.waitFor(async () =>
      expect((await bridge.getSnapshot()).followed).toMatchObject({
        model: "anthropic/claude-opus-4-6",
        effort: "high",
        modes: { permission: "full_access", interaction: "default" },
      }),
    );
    expect(await bridge.checkpointsList("s-preview-1")).toHaveLength(1);
  });
});
