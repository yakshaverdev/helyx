// Test-only fake `MobileTunnelTransport` speaking real wire protocol 1 JSON
// frames over `createWireMobileBridge` + `WireClient`. Used by Mobile store,
// codingStore, and checkpoints tests so they exercise the real wire stack.

import type { JsonObject, TunnelEvent } from "../../../shared/wire";
import { createWireMobileBridge, type Bridge, type MobileTunnelTransport } from "../lib/bridge";
import { parsePairLink } from "../lib/pairing";
import type { Provider } from "../lib/types";

export const MOCK_LINK =
  "helyx-pair:1:" +
  btoa(
    JSON.stringify({
      a: "192.168.1.20:7878",
      t: "mock-token",
      p: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
      k: "client",
      n: "studio",
      r: ["100.101.7.3:7878"],
    }),
  )
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");

export const SAMPLE_PROVIDERS: Provider[] = [
  {
    id: "kestrel",
    harness: true,
    available: true,
    models: ["large-4", "small-4"],
    modelInfo: [
      { id: "large-4", displayName: "Kestrel Large 4", billing: "subscription", contextWindow: 1_000_000, effortLevels: ["low", "medium", "high", "max"], defaultEffort: "high" },
      { id: "small-4", displayName: "Kestrel Small 4", billing: "subscription", contextWindow: 200_000, effortLevels: [], defaultEffort: null },
    ],
  },
  {
    id: "orrery",
    harness: true,
    available: true,
    models: ["pro-2", "flash-2"],
    modelInfo: [
      { id: "pro-2", displayName: "Orrery Pro 2", billing: "unknown", contextWindow: 400_000, effortLevels: ["minimal", "low", "medium", "high"], defaultEffort: "medium" },
      { id: "flash-2", displayName: "Orrery Flash 2", billing: "unknown", contextWindow: 1_000_000, effortLevels: [], defaultEffort: null },
    ],
  },
  {
    id: "tessera",
    harness: false,
    available: true,
    models: ["code-3", "code-mini"],
    modelInfo: [
      { id: "code-3", displayName: "Tessera Code 3", billing: "api", contextWindow: 200_000, effortLevels: ["low", "high"], defaultEffort: "low" },
      { id: "code-mini", displayName: "Tessera Code Mini", billing: "api", contextWindow: 128_000, effortLevels: [], defaultEffort: null },
    ],
  },
  {
    id: "local",
    harness: false,
    available: true,
    models: ["qwen-32b"],
    modelInfo: [{ id: "qwen-32b", displayName: "Qwen 32B", billing: "api", contextWindow: 64_000, effortLevels: [], defaultEffort: null }],
  },
  { id: "lumen", harness: true, available: false, models: [], modelInfo: [], reason: "not_found" },
  { id: "fake", harness: false, available: true, models: ["echo"], modelInfo: [] },
];

interface FakeSession {
  id: string;
  instance_id: string;
  seq: number;
  title: string;
  cwd: string;
  project: string;
  model: string;
  status: "idle" | "running" | "waiting" | "stopped";
  active_at: number;
  running: boolean;
  inbox: {
    pinned: boolean;
    snoozed_until: number | null;
    settled_at: number | null;
    archived_at: number | null;
    last_read_seq: number;
    inbox: "working" | "waiting" | "active" | "settled" | "archived";
    unread: boolean;
  };
  messages: JsonObject[];
  asks: JsonObject[];
  checkpoints: JsonObject[];
}

function wireRecord(s: FakeSession): JsonObject {
  return {
    session: s.id,
    project: s.project,
    title: s.title,
    labels: [],
    archived: s.inbox.inbox === "archived",
    created_at: s.active_at - 600,
    updated_at: s.active_at,
    cwd: s.cwd,
    model: s.model,
    prompt: s.title,
    active_at: s.active_at,
    parent: null,
    status: s.status,
    ...s.inbox,
  };
}

function wireSnapshot(s: FakeSession): JsonObject {
  return {
    instance_id: s.instance_id,
    seq: s.seq,
    messages: s.messages,
    older: 0,
    turn: s.running ? { id: "t1", partial: null, elapsed_ms: 100 } : null,
    model: s.model,
    permission_mode: "supervised",
    interaction_mode: "default",
    queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
    persisting: true,
    asks: s.asks,
    activated: [],
    usage: { input: 0, output: 0, cache_read: 0, cache_write: 0, cost: 0, unknown: false, list: false },
    context: { tokens: 1000, window: 200_000, model: s.model, bytes: 0 },
  };
}

/** Creates a test `Bridge` backed by `createWireMobileBridge` over an in-memory protocol-1 server. */
export function createFakeMobileBridge(now = () => Math.floor(Date.now() / 1000)): Bridge {
  const t0 = now();
  const baseInbox = (state: FakeSession["inbox"]["inbox"] = "active") => ({
    pinned: false,
    snoozed_until: null,
    settled_at: null,
    archived_at: null,
    last_read_seq: 0,
    inbox: state,
    unread: false,
  });

  const sessions = new Map<string, FakeSession>([
    [
      "s-hero",
      {
        id: "s-hero",
        instance_id: "inst-hero",
        seq: 1,
        title: "Tighten the mobile wire client",
        cwd: "/home/dev/helyx",
        project: "helyx",
        model: "kestrel/large-4",
        status: "idle",
        active_at: t0 - 60,
        running: false,
        inbox: baseInbox("active"),
        messages: [{ id: "u-hero-1", role: "user", content: [{ type: "text", text: "Wire up the mobile client." }] }],
        asks: [],
        checkpoints: [],
      },
    ],
    [
      "s-docs",
      {
        id: "s-docs",
        instance_id: "inst-docs",
        seq: 1,
        title: "Document client kit changes",
        cwd: "/home/dev/helyx",
        project: "helyx",
        model: "kestrel/large-4",
        status: "idle",
        active_at: t0 - 120,
        running: false,
        inbox: baseInbox("active"),
        messages: [{ id: "u-docs-1", role: "user", content: [{ type: "text", text: "Update docs." }] }],
        asks: [],
        checkpoints: [
          { turn_id: "turn-docs-2", ref: "refs/helyx/checkpoints/s-docs/turn-docs-2", sha: "9a12b34", created_at: t0 - 100 },
          { turn_id: "turn-docs-1", ref: "refs/helyx/checkpoints/s-docs/turn-docs-1", sha: "4be01c2", created_at: t0 - 200 },
        ],
      },
    ],
    [
      "s-ffi",
      {
        id: "s-ffi",
        instance_id: "inst-ffi",
        seq: 1,
        title: "Trim Rust FFI bindings",
        cwd: "/home/dev/helyx",
        project: "helyx",
        model: "kestrel/large-4",
        status: "running",
        active_at: t0 - 30,
        running: true,
        inbox: baseInbox("working"),
        messages: [{ id: "u-ffi-1", role: "user", content: [{ type: "text", text: "Run tests." }] }],
        asks: [],
        checkpoints: [],
      },
    ],
    [
      "s-pairing",
      {
        id: "s-pairing",
        instance_id: "inst-pairing",
        seq: 1,
        title: "Verify pairing link flow",
        cwd: "/home/dev/helyx",
        project: "helyx",
        model: "kestrel/large-4",
        status: "waiting",
        active_at: t0 - 240,
        running: false,
        inbox: baseInbox("waiting"),
        messages: [{ id: "u-pair-1", role: "user", content: [{ type: "text", text: "Test pairing." }] }],
        asks: [
          {
            ask_id: "ask-approval",
            call_id: "call-approval",
            tool: "bash",
            request: { kind: "approval", text: "Run cargo test", tool: "bash", provider: null, arguments: '{"command":"cargo test"}' },
          },
        ],
        checkpoints: [],
      },
    ],
    [
      "s-store",
      {
        id: "s-store",
        instance_id: "inst-store",
        seq: 1,
        title: "Pick storage backend",
        cwd: "/home/dev/helyx",
        project: "helyx",
        model: "kestrel/large-4",
        status: "waiting",
        active_at: t0 - 300,
        running: false,
        inbox: baseInbox("waiting"),
        messages: [{ id: "u-store-1", role: "user", content: [{ type: "text", text: "Choose storage." }] }],
        asks: [
          {
            ask_id: "ask-form",
            call_id: "call-form",
            tool: "ask_user",
            request: {
              kind: "form",
              text: "Where should state live?",
              questions: [
                {
                  question: "Where should state live?",
                  header: "Storage",
                  options: [
                    { label: "The Hub database", description: "SQLite" },
                    { label: "Flat files", description: "JSON on disk" },
                  ],
                  multi_select: false,
                },
              ],
            },
          },
        ],
        checkpoints: [],
      },
    ],
    [
      "s-preview",
      {
        id: "s-preview",
        instance_id: "inst-preview",
        seq: 1,
        title: "Deploy the preview of the docs site",
        cwd: "/home/dev/site",
        project: "site",
        model: "kestrel/large-4",
        status: "waiting",
        active_at: t0 - 900,
        running: false,
        inbox: baseInbox("waiting"),
        messages: [{ id: "u-prev-1", role: "user", content: [{ type: "text", text: "Deploy preview." }] }],
        asks: [
          {
            ask_id: "ask-secret",
            call_id: "call-secret",
            tool: "request_secret",
            request: {
              kind: "secret",
              text: "WEBHOOK_SIGNING_KEY",
              label: "WEBHOOK_SIGNING_KEY",
              hint: "The signing key of the preview webhook.",
              delivery: "file",
            },
          },
        ],
        checkpoints: [],
      },
    ],
  ]);

  const listeners = new Set<(connId: number, event: TunnelEvent) => void>();
  const subs = new Map<string, string>(); // sessionId -> subId
  const savedPins = new Map<string, string>([["studio", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]]);
  let activeConnId = 0;
  let nextSub = 1;
  let nextTurn = 1;

  const emitEvent = (connId: number, event: TunnelEvent) => {
    for (const l of [...listeners]) l(connId, event);
  };

  const emitFrames = (connId: number, epoch: number, frames: JsonObject[], delayMs = 20) => {
    setTimeout(() => {
      if (connId !== activeConnId) return;
      emitEvent(connId, { kind: "frames", epoch, frames: frames.map((f) => JSON.stringify(f)) });
    }, delayMs);
  };

  const connect = (connId: number, remote: string | null) => {
    activeConnId = connId;
    subs.clear();
    setTimeout(() => {
      if (connId !== activeConnId) return;
      emitEvent(connId, { kind: "status", epoch: 1, status: { kind: "connected", extensions: ["coding"], remote } });
    }, 10);
  };

  const transport: MobileTunnelTransport = {
    connectLocal: async (connId) => connect(connId, null),
    connectPair: async (connId, link) => {
      const parsed = parsePairLink(link);
      if (!parsed.ok) throw new Error(parsed.reason);
      savedPins.set(`pin.${parsed.value.pin}`, parsed.value.pin);
      connect(connId, `${parsed.value.host}:${parsed.value.port}`);
      return parsed.value.name;
    },
    connectPaired: async (connId, name) => connect(connId, `${name}:7878`),
    disconnect: async (connId) => {
      if (connId === null || connId === activeConnId) {
        activeConnId = 0;
        subs.clear();
      }
    },
    forgetPairing: async (name) => {
      savedPins.delete(name);
    },
    pairingName: async (link) => {
      const parsed = parsePairLink(link);
      if (!parsed.ok) throw new Error(parsed.reason);
      return parsed.value.name;
    },
    pairingPin: async (name) => savedPins.get(name) ?? null,
    becameActive: async () => {},
    breakConnection: () => {},
    addEventListener: (l) => {
      listeners.add(l);
      return () => listeners.delete(l);
    },
    send: (connId, epoch, frames) => {
      for (const raw of frames) {
        const req = JSON.parse(raw) as { type: string; id?: string; op?: string; params?: JsonObject };
        if (req.type !== "req" || !req.id || !req.op) continue;
        const id = req.id;
        const p = req.params ?? {};
        const ok = (result: JsonObject = {}, delayMs = 20) =>
          emitFrames(connId, epoch, [{ type: "res", id, ok: true, result }], delayMs);
        const err = (code: string, text: string, delayMs = 20) =>
          emitFrames(connId, epoch, [{ type: "res", id, ok: false, error: { code, text } }], delayMs);

        switch (req.op) {
          case "records.subscribe":
            ok({ records: [...sessions.values()].map(wireRecord), more: false });
            break;
          case "providers.list":
            ok({
              providers: SAMPLE_PROVIDERS.map((pr) => ({
                id: pr.id,
                kind: pr.harness ? "harness" : "api",
                available: pr.available,
                models: pr.models,
                model_info: pr.modelInfo.map((mi) => ({
                  id: mi.id,
                  display_name: mi.displayName,
                  billing: mi.billing ?? "unknown",
                  context_window: mi.contextWindow,
                  effort_levels: mi.effortLevels,
                  default_effort: mi.defaultEffort,
                  legacy: mi.legacy ?? false,
                })),
                ...(pr.reason ? { reason: pr.reason } : {}),
              })),
            });
            break;
          case "sessions.saved":
            ok({ items: [], next: null });
            break;
          case "sessions.live":
            ok({ sessions: [] });
            break;
          case "worktrees.list":
            ok({ worktrees: [] });
            break;
          case "subscribe": {
            const sid = String(p.session ?? "");
            const s = sessions.get(sid);
            if (!s) {
              err("session_not_found", `unknown session ${sid}`);
              break;
            }
            const sub = `sub-${nextSub++}`;
            subs.set(sid, sub);
            ok({ sub, snapshot: wireSnapshot(s) });
            break;
          }
          case "unsubscribe": {
            const target = String(p.sub ?? "");
            for (const [sid, sub] of subs) if (sub === target) subs.delete(sid);
            ok();
            break;
          }
          case "start": {
            const sid = `s-new-${nextTurn++}`;
            const s: FakeSession = {
              id: sid,
              instance_id: `inst-${sid}`,
              seq: 0,
              title: "New thread",
              cwd: typeof p.cwd === "string" ? p.cwd : "/home/dev/helyx",
              project: "helyx",
              model: typeof p.model === "string" ? p.model : "kestrel/large-4",
              status: "idle",
              active_at: now(),
              running: false,
              inbox: baseInbox("active"),
              messages: [],
              asks: [],
              checkpoints: [],
            };
            sessions.set(sid, s);
            emitFrames(connId, epoch, [
              { type: "res", id, ok: true, result: { session: sid } },
              { type: "record", change: { kind: "new", record: wireRecord(s) } },
            ]);
            break;
          }
          case "prompt": {
            const sid = String(p.session ?? "");
            const text = String(p.text ?? "");
            if (text.includes("/fail")) {
              err("failed", "refused by mock");
              break;
            }
            const s = sessions.get(sid);
            if (!s) {
              err("session_not_found", "missing");
              break;
            }
            ok();
            const sub = subs.get(sid);
            const turnId = `turn-${nextTurn++}`;
            s.running = true;
            s.status = "running";
            const userMsg: JsonObject = { id: `u-${turnId}`, role: "user", content: [{ type: "text", text }] };
            s.messages.push(userMsg);
            if (sub) {
              const ev = (seq: number, type: string, data: JsonObject): JsonObject => ({
                type: "event",
                sub,
                event: { session_id: sid, instance_id: s.instance_id, turn_id: turnId, seq, type, data },
              });
              emitFrames(
                connId,
                epoch,
                [ev(++s.seq, "turn_start", {}), ev(++s.seq, "message_end", { message: userMsg })],
                30,
              );
              setTimeout(() => {
                if (connId !== activeConnId) return;
                s.running = false;
                s.status = "idle";
                s.checkpoints.unshift({
                  turn_id: turnId,
                  ref: `refs/helyx/checkpoints/${sid}/${turnId}`,
                  sha: "abc1234",
                  created_at: now(),
                });
                const replyMsg: JsonObject = {
                  id: `a-${turnId}`,
                  role: "assistant",
                  content: [{ type: "text", text: `Done: ${text}` }],
                };
                s.messages.push(replyMsg);
                const curSub = subs.get(sid);
                if (curSub) {
                  emitEvent(connId, {
                    kind: "frames",
                    epoch,
                    frames: [
                      JSON.stringify({
                        type: "event",
                        sub: curSub,
                        event: { session_id: sid, instance_id: s.instance_id, turn_id: turnId, seq: ++s.seq, type: "message_end", data: { message: replyMsg } },
                      }),
                      JSON.stringify({
                        type: "event",
                        sub: curSub,
                        event: { session_id: sid, instance_id: s.instance_id, turn_id: turnId, seq: ++s.seq, type: "turn_end", data: { outcome: "done" } },
                      }),
                    ],
                  });
                }
              }, 2_500);
            }
            break;
          }
          case "steer":
          case "follow_up":
          case "abort":
          case "stop":
          case "set_model":
          case "set_mode":
          case "compact":
          case "push.register":
          case "push.unregister":
            ok();
            break;
          case "answer": {
            const sid = String(p.session ?? "");
            const askId = String(p.ask_id ?? "");
            const ans = (p.answer as JsonObject | undefined) ?? {};
            const s = sessions.get(sid);
            if (!s) {
              err("session_not_found", "missing");
              break;
            }
            const cancelled = ans.cancelled === true;
            s.asks = s.asks.filter((a) => a.ask_id !== askId);
            s.status = cancelled ? "idle" : "running";
            s.inbox.inbox = cancelled ? "active" : "working";
            const out: JsonObject[] = [{ type: "res", id, ok: true, result: {} }];
            const sub = subs.get(sid);
            if (sub) {
              out.push({
                type: "event",
                sub,
                event: {
                  session_id: sid,
                  instance_id: s.instance_id,
                  turn_id: "t1",
                  seq: ++s.seq,
                  type: "ask_end",
                  data: { ask_id: askId, outcome: cancelled ? "ended" : "answered" },
                },
              });
              if (cancelled) {
                out.push({
                  type: "event",
                  sub,
                  event: {
                    session_id: sid,
                    instance_id: s.instance_id,
                    turn_id: "t1",
                    seq: ++s.seq,
                    type: "turn_end",
                    data: { outcome: "aborted" },
                  },
                });
              }
            }
            out.push({ type: "record", change: { kind: "changed", record: wireRecord(s) } });
            emitFrames(connId, epoch, out);
            break;
          }
          case "session.organize": {
            const sid = String(p.session ?? "");
            const s = sessions.get(sid);
            if (!s) {
              err("session_not_found", "missing");
              break;
            }
            const action = String(p.action ?? "");
            if (action === "pin") s.inbox.pinned = true;
            else if (action === "unpin") s.inbox.pinned = false;
            else if (action === "snooze") s.inbox.snoozed_until = typeof p.snoozed_until === "number" ? p.snoozed_until : null;
            else if (action === "unsnooze") s.inbox.snoozed_until = null;
            else if (action === "settle") {
              s.inbox.settled_at = now();
              s.inbox.inbox = "settled";
            } else if (action === "reopen") {
              s.inbox.settled_at = null;
              s.inbox.archived_at = null;
              s.inbox.inbox = "active";
            } else if (action === "archive") {
              s.inbox.archived_at = now();
              s.inbox.inbox = "archived";
            } else if (action === "mark_read") {
              s.inbox.unread = false;
            }
            const record = wireRecord(s);
            emitFrames(connId, epoch, [
              { type: "res", id, ok: true, result: { record } },
              { type: "record", change: { kind: "changed", record } },
            ]);
            break;
          }
          case "sessions.search": {
            const q = String(p.query ?? "").toLowerCase();
            const items = [...sessions.values()]
              .filter((s) => s.title.toLowerCase().includes(q) || s.id.toLowerCase().includes(q))
              .map((s) => ({ id: s.id, cwd: s.cwd, model: s.model, mtime: s.active_at, snippet: s.title }));
            ok({ items });
            break;
          }
          case "git.diff":
            ok(
              {
                diff: "diff --git a/clients/rust/net/src/pair.rs b/clients/rust/net/src/pair.rs\n@@ -1,1 +1,2 @@\n old\n+new\n",
                truncated: false,
                files: [
                  { path: "clients/rust/net/src/pair.rs", status: "modified", added: 12, removed: 3 },
                  { path: "clients/rust/net/tests/pair.rs", status: "added", added: 20, removed: 0 },
                ],
              },
              100,
            );
            break;
          case "git.commit":
            ok({ sha: "c0ffee1d" }, 100);
            break;
          case "git.push":
            ok({ output: "pushed" }, 100);
            break;
          case "checkpoints.list": {
            const sid = String(p.session ?? "");
            const s = sessions.get(sid);
            ok({ checkpoints: s?.checkpoints ?? [] }, 100);
            break;
          }
          case "checkpoints.diff":
            ok({ diff: "", truncated: false }, 100);
            break;
          case "checkpoints.restore":
            ok({ restored: true, turn_id: String(p.turn_id ?? "") });
            break;
          case "commands.list":
            err("unknown_op", "unknown op");
            break;
          default:
            ok({});
            break;
        }
      }
    },
  };

  return createWireMobileBridge(transport);
}
