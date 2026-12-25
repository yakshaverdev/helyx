// Browser Preview Mode & test mock over `FakeTunnel` + `createWireBridge`.
// Exercises the real `WireClient` protocol implementation end-to-end instead of
// maintaining a separate mock state machine.

import { FakeTunnel, type JsonObject } from "../../../shared/wire";
import { createWireBridge, type Bridge, type HostAdapter, type HostInfo } from "./bridge";
import { parsePairLink, validPeerName } from "./pairing";
import type { ActiveServer, PairedPeer, PairedServer, ServerTarget } from "./types";

const NOW = Math.floor(Date.now() / 1000);
const CWD = "/Users/dev/code/helyx";

interface MockSession {
  id: string;
  instance_id: string;
  seq: number;
  title: string;
  cwd: string;
  model: string;
  permission_mode: string;
  interaction_mode: string;
  status: "idle" | "running" | "waiting" | "stopped";
  active_at: number;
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
}

function makeRecord(s: MockSession): JsonObject {
  return {
    session: s.id,
    project: null,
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

function makeSnapshot(s: MockSession): JsonObject {
  return {
    instance_id: s.instance_id,
    seq: s.seq,
    messages: s.messages,
    older: 0,
    turn: null,
    model: s.model,
    permission_mode: s.permission_mode,
    interaction_mode: s.interaction_mode,
    queue: { steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0 },
    persisting: true,
    asks: s.asks,
    activated: [],
    usage: { input: 1200, output: 420, cache_read: 0, cache_write: 0, cost: 0.01, unknown: false, list: false },
    context: { tokens: 1620, window: 200_000, model: s.model, bytes: 0 },
  };
}

function toBase64Url(str: string): string {
  return btoa(str).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** Browser Preview Mode & test `Bridge` backed by `FakeTunnel` + `WireClient`. */
export function createMockBridge(): Bridge {
  const tunnel = new FakeTunnel();

  const sessions = new Map<string, MockSession>([
    [
      "s-preview-1",
      {
        id: "s-preview-1",
        instance_id: "inst-1",
        seq: 2,
        title: "Tighten wire diff decoder",
        cwd: CWD,
        model: "anthropic/claude-sonnet-4-6",
        permission_mode: "auto_accept_edits",
        interaction_mode: "default",
        status: "idle",
        active_at: NOW - 120,
        inbox: {
          pinned: true,
          snoozed_until: null,
          settled_at: null,
          archived_at: null,
          last_read_seq: 2,
          inbox: "active",
          unread: false,
        },
        messages: [
          { id: "u1", role: "user", content: [{ type: "text", text: "Decode wire diff blocks cleanly." }] },
          {
            id: "a1",
            role: "assistant",
            content: [{ type: "text", text: "Decoded signed hunk lines into numbered rows." }],
          },
        ],
        asks: [],
      },
    ],
    [
      "s-preview-2",
      {
        id: "s-preview-2",
        instance_id: "inst-2",
        seq: 1,
        title: "Approve migration command",
        cwd: CWD,
        model: "anthropic/claude-sonnet-4-6",
        permission_mode: "supervised",
        interaction_mode: "default",
        status: "waiting",
        active_at: NOW - 30,
        inbox: {
          pinned: false,
          snoozed_until: null,
          settled_at: null,
          archived_at: null,
          last_read_seq: 0,
          inbox: "waiting",
          unread: true,
        },
        messages: [{ id: "u2", role: "user", content: [{ type: "text", text: "Run the migration." }] }],
        asks: [
          {
            ask_id: "ask-1",
            call_id: "call-1",
            tool: "bash",
            request: {
              kind: "approval",
              text: "Run mix ecto.migrate",
              tool: "bash",
              provider: null,
              arguments: '{"command":"mix ecto.migrate"}',
            },
          },
        ],
      },
    ],
  ]);

  let peers: PairedPeer[] = [
    { kind: "client", name: "iphone", created_at: NOW - 86_400, connected: true },
    { kind: "client", name: "ipad", created_at: NOW - 172_800, connected: false },
  ];
  let activeServer: ActiveServer = { kind: "local" };
  let pairedServers: PairedServer[] = [];
  const hostListeners = new Set<(info: HostInfo) => void>();
  const subs = new Map<string, string>(); // sessionId -> subId
  let nextSub = 1;
  let nextSession = 3;

  const getHost = (): HostInfo => ({
    dataDir: "/tmp/helyx-preview",
    initialCwd: CWD,
    activeServer,
    pairedServers: [...pairedServers],
  });

  const emitHost = () => {
    const info = getHost();
    for (const h of hostListeners) h(info);
  };

  tunnel.onSend = (epoch, frames) => {
    const replies: JsonObject[] = [];
    for (const raw of frames) {
      const req = JSON.parse(raw) as { type: string; id?: string; op?: string; params?: JsonObject };
      if (req.type !== "req" || !req.id || !req.op) continue;
      const id = req.id;
      const p = req.params ?? {};

      const ok = (result: JsonObject = {}) => replies.push({ type: "res", id, ok: true, result });
      const err = (code: string, text: string) => replies.push({ type: "res", id, ok: false, error: { code, text } });

      switch (req.op) {
        case "records.subscribe":
          ok({ records: [...sessions.values()].map(makeRecord), more: false });
          break;
        case "records.unsubscribe":
          ok();
          break;
        case "providers.list":
          ok({
            providers: [
              {
                id: "anthropic",
                kind: "api",
                available: true,
                models: ["claude-sonnet-4-6", "claude-opus-4-6"],
                model_info: [
                  {
                    id: "claude-sonnet-4-6",
                    display_name: "Claude Sonnet 4.6",
                    billing: "api",
                    context_window: 200_000,
                    effort_levels: ["low", "medium", "high"],
                    default_effort: "medium",
                    legacy: false,
                  },
                ],
              },
            ],
          });
          break;
        case "sessions.saved":
          ok({ items: [], next: null });
          break;
        case "sessions.live":
          ok({ sessions: [] });
          break;
        case "worktrees.list":
          ok({ worktrees: [{ path: CWD, branch: "main", head: "abc1234", dirty: 0, ahead: 0, behind: 0 }] });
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
          ok({ sub, snapshot: makeSnapshot(s) });
          break;
        }
        case "unsubscribe": {
          const targetSub = typeof p.sub === "string" ? p.sub : null;
          if (targetSub) {
            for (const [sid, sub] of subs) {
              if (sub === targetSub) subs.delete(sid);
            }
          }
          ok();
          break;
        }
        case "start": {
          const sid = `s-preview-${nextSession++}`;
          const s: MockSession = {
            id: sid,
            instance_id: `inst-${nextSession}`,
            seq: 0,
            title: "New thread",
            cwd: typeof p.cwd === "string" ? p.cwd : CWD,
            model: typeof p.model === "string" ? p.model : "anthropic/claude-sonnet-4-6",
            permission_mode: typeof p.permission_mode === "string" ? p.permission_mode : "auto_accept_edits",
            interaction_mode: typeof p.interaction_mode === "string" ? p.interaction_mode : "default",
            status: "idle",
            active_at: Math.floor(Date.now() / 1000),
            inbox: {
              pinned: false,
              snoozed_until: null,
              settled_at: null,
              archived_at: null,
              last_read_seq: 0,
              inbox: "active",
              unread: false,
            },
            messages: [],
            asks: [],
          };
          sessions.set(sid, s);
          ok({ session: sid });
          replies.push({ type: "record", change: { kind: "new", record: makeRecord(s) } });
          break;
        }
        case "resume":
          ok({ session: String(p.id ?? "") });
          break;
        case "prompt":
        case "steer":
        case "follow_up": {
          const sid = String(p.session ?? "");
          const text = String(p.text ?? "");
          const s = sessions.get(sid);
          if (!s) {
            err("session_not_found", `unknown session ${sid}`);
            break;
          }
          ok();
          const sub = subs.get(sid);
          const userMsg: JsonObject = { id: `u-${++s.seq}`, role: "user", content: [{ type: "text", text }] };
          s.messages.push(userMsg);
          const replyMsg: JsonObject = {
            id: `a-${s.seq + 1}`,
            role: "assistant",
            content: [{ type: "text", text: `Preview reply to: ${text}` }],
          };
          s.messages.push(replyMsg);
          if (sub) {
            const ev = (seq: number, type: string, data: JsonObject): JsonObject => ({
              type: "event",
              sub,
              event: { session_id: sid, instance_id: s.instance_id, turn_id: "t1", seq, type, data },
            });
            replies.push(ev(s.seq, "message_end", { message: userMsg }));
            replies.push(ev(++s.seq, "message_end", { message: replyMsg }));
          }
          break;
        }
        case "answer": {
          const sid = String(p.session ?? "");
          const askId = String(p.ask_id ?? "");
          const s = sessions.get(sid);
          if (s) {
            s.asks = s.asks.filter((a) => a.ask_id !== askId);
            s.status = "idle";
            s.inbox.inbox = "active";
          }
          ok();
          const sub = s ? subs.get(sid) : undefined;
          if (s && sub) {
            replies.push({
              type: "event",
              sub,
              event: {
                session_id: sid,
                instance_id: s.instance_id,
                turn_id: "t1",
                seq: ++s.seq,
                type: "ask_end",
                data: { ask_id: askId, outcome: "answered" },
              },
            });
          }
          if (s) {
            replies.push({ type: "record", change: { kind: "changed", record: makeRecord(s) } });
          }
          break;
        }
        case "abort":
          ok();
          break;
        case "set_model": {
          const sid = String(p.session ?? "");
          const model = String(p.model ?? "");
          const s = sessions.get(sid);
          if (s && model) {
            s.model = model;
            ok();
            const sub = subs.get(sid);
            if (sub) {
              replies.push({
                type: "event",
                sub,
                event: {
                  session_id: sid,
                  instance_id: s.instance_id,
                  turn_id: null,
                  seq: ++s.seq,
                  type: "model_change",
                  data: { model },
                },
              });
            }
            replies.push({ type: "record", change: { kind: "changed", record: makeRecord(s) } });
          } else {
            ok();
          }
          break;
        }
        case "set_mode": {
          const sid = String(p.session ?? "");
          const s = sessions.get(sid);
          if (s) {
            if (typeof p.permission_mode === "string") s.permission_mode = p.permission_mode;
            if (typeof p.interaction_mode === "string") s.interaction_mode = p.interaction_mode;
          }
          ok();
          break;
        }
        case "session.organize": {
          const sid = String(p.session ?? "");
          const s = sessions.get(sid);
          if (!s) {
            err("session_not_found", `unknown session ${sid}`);
            break;
          }
          const action = String(p.action ?? "");
          if (action === "pin") s.inbox.pinned = true;
          else if (action === "unpin") s.inbox.pinned = false;
          else if (action === "snooze") s.inbox.snoozed_until = typeof p.snoozed_until === "number" ? p.snoozed_until : null;
          else if (action === "unsnooze") s.inbox.snoozed_until = null;
          else if (action === "settle") s.inbox.inbox = "settled";
          else if (action === "archive") s.inbox.inbox = "archived";
          else if (action === "reopen") s.inbox.inbox = "active";
          else if (action === "mark_read") s.inbox.unread = false;
          const record = makeRecord(s);
          ok({ record });
          replies.push({ type: "record", change: { kind: "changed", record } });
          break;
        }
        case "sessions.search":
          ok({ items: [] });
          break;
        case "session.aside":
          ok({ text: `Side note for: ${String(p.text ?? "")}` });
          break;
        case "session.handoff":
          ok({ prompt: `Continue from ${String(p.session ?? "")}`, source_session: String(p.session ?? "") });
          break;
        case "git.diff":
          ok({ diff: "", truncated: false, files: [] });
          break;
        case "git.commit":
          ok({ sha: "deadbeef" });
          break;
        case "git.push":
          ok({ output: "Everything up-to-date" });
          break;
        case "checkpoints.list":
          ok({
            checkpoints:
              p.session === "s-preview-1"
                ? [{ turn_id: "t1", ref: "refs/helyx/checkpoints/s-preview-1/t1", sha: "9f2c41a", created_at: NOW - 60 }]
                : [],
          });
          break;
        case "checkpoints.diff":
          ok({ diff: "", truncated: false });
          break;
        case "checkpoints.restore":
          ok({ restored: true, turn_id: String(p.turn_id ?? "") });
          break;
        case "pair.create": {
          const name = String(p.name ?? "");
          if (!validPeerName(name)) {
            err("bad_params", "name must be 1 to 64 of a-z, 0-9, and _");
            break;
          }
          const body = toBase64Url(
            JSON.stringify({
              a: "100.64.0.1:4443",
              t: "preview_bootstrap_token",
              p: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
              k: "client",
              n: name,
            }),
          );
          ok({ link: `helyx-pair:1:${body}`, expires_ms: 600_000 });
          break;
        }
        case "pair.list":
          ok({ peers: peers.map((peer) => ({ ...peer })) });
          break;
        case "pair.revoke": {
          const kind = String(p.kind ?? "");
          const name = String(p.name ?? "");
          peers = peers.filter((peer) => !(peer.kind === kind && peer.name === name));
          ok();
          break;
        }
        default:
          ok({ ok: true, op: req.op });
          break;
      }
    }
    if (replies.length > 0) {
      queueMicrotask(() => tunnel.emitFrames(replies, epoch));
    }
  };

  tunnel.connect(["coding"], null);

  const host: HostAdapter = {
    preview: true,
    getHostInfo: async () => getHost(),
    onHostInfo: (handler) => {
      hostListeners.add(handler);
      return () => hostListeners.delete(handler);
    },
    onMenu: async () => () => {},
    connectPair: async (rawLink) => {
      const parsed = parsePairLink(rawLink);
      if (!parsed.ok) throw new Error(parsed.error);
      const existing = pairedServers.find((s) => s.name === parsed.name);
      if (existing && existing.address !== parsed.address) {
        throw new Error(`the name ${parsed.name} is paired with ${existing.address}; make a link with another name`);
      }
      const server: PairedServer = { name: parsed.name, address: parsed.address };
      if (!existing) {
        pairedServers = [...pairedServers, server].sort((a, b) => a.name.localeCompare(b.name));
      }
      activeServer = { kind: "paired", ...server };
      subs.clear();
      emitHost();
      tunnel.connect(["coding"], server.address);
      return server;
    },
    selectServer: async (target: ServerTarget) => {
      if (target.kind === "local") {
        activeServer = { kind: "local" };
        subs.clear();
        emitHost();
        tunnel.connect(["coding"], null);
      } else {
        const found = pairedServers.find((s) => s.name === target.name);
        if (!found) throw new Error(`no paired server is named ${target.name}`);
        activeServer = { kind: "paired", ...found };
        subs.clear();
        emitHost();
        tunnel.connect(["coding"], found.address);
      }
    },
    removePairedServer: async (name) => {
      const idx = pairedServers.findIndex((s) => s.name === name);
      if (idx === -1) throw new Error(`no paired server is named ${name}`);
      pairedServers = pairedServers.filter((s) => s.name !== name);
      const wasActive = activeServer.kind === "paired" && activeServer.name === name;
      if (wasActive) {
        activeServer = { kind: "local" };
        subs.clear();
      }
      emitHost();
      if (wasActive) {
        tunnel.connect(["coding"], null);
      }
    },
    saveLargePaste: async () => "/tmp/helyx-preview/paste.txt",
    openInFinder: async () => {},
    pickFolder: async () => null,
    pickFiles: async () => [],
  };

  return createWireBridge(tunnel, host, getHost());
}
