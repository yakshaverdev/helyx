// A mock Helyx server behind the `Bridge` seam, for Expo Go, a web preview,
// and the unit tests. It keeps a records feed with projects, open asks of
// each kind, a running turn, and the replies of each helper op, and it plays
// a short turn for each prompt. Its names are fixtures: the server gives the
// real providers and models.

import type { Bridge } from "./bridge";
import { parsePairLink } from "./pairing";
import type {
  Ask,
  AskAnswer,
  Block,
  Checkpoint,
  GitFile,
  Inbox,
  Message,
  NewWorktree,
  OrganizeAction,
  Outcome,
  Provider,
  Record,
  Row,
  SessionState,
  Snapshot,
  Status,
  WireReply,
  Worktree,
} from "./types";

export interface MockOptions {
  /** The time of the fixtures, in Unix seconds. */
  now?: () => number;
  /** The pace of a played turn: 1 is real time, 0 plays each step at once. */
  pace?: number;
}

interface MockSession {
  state: SessionState;
  cwd: string;
  checkpoints: Checkpoint[];
  /** The rest of the played turn, after an ask is answered. */
  resume: (() => void) | null;
}

const OPEN: Inbox = { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, lastReadSeq: 0, state: "active", unread: false };

let ids = 0;
const nextId = (prefix: string) => `${prefix}-${++ids}`;

const text = (t: string): Block => ({ type: "text", text: t });

function message(role: Message["role"], body: string, extra: Partial<Message> = {}): Message {
  return {
    id: nextId(role === "user" ? "u" : role === "assistant" ? "a" : "r"),
    role,
    content: body ? [text(body)] : [],
    model: null,
    stopReason: null,
    toolCallId: null,
    toolName: null,
    isError: false,
    uiBlocks: [],
    ...extra,
  };
}

function call(name: string, args: object, result: string | null = "ok", extra: Partial<Message> = {}): Row {
  const id = nextId("call");
  return {
    type: "call",
    call: { type: "toolCall", id, name, arguments: JSON.stringify(args) },
    result: result === null ? null : message("toolResult", result, { toolCallId: id, toolName: name, ...extra }),
  };
}

const say = (role: Message["role"], body: string): Row => ({ type: "message", message: message(role, body) });

function session(model: string, rows: Row[], extra: Partial<SessionState> = {}): SessionState {
  return {
    instanceId: nextId("inst"),
    seq: rows.length,
    model,
    running: false,
    more: false,
    queue: { steers: 0, followUps: 0, running: 0, held: 0, waiting: 0 },
    notices: [],
    asks: [],
    answering: null,
    rows,
    partial: null,
    uiBlocks: [],
    outcome: null,
    usage: { input: 182_000, output: 9_400, cacheRead: 140_000, cacheWrite: 12_000, cost: null, contextTokens: 152_000, contextWindow: 400_000 },
    ...extra,
  };
}

const PAIRING_DIFF = `diff --git a/clients/rust/net/src/pair.rs b/clients/rust/net/src/pair.rs
index 3f2a1c0..9f2c41a 100644
--- a/clients/rust/net/src/pair.rs
+++ b/clients/rust/net/src/pair.rs
@@ -40,9 +40,12 @@ impl Pairing {
     pub fn reconnect(&mut self) -> Result<(), Fault> {
-        let socket = self.open()?;
-        self.state = State::Open(socket);
+        // A second reconnect waits for the first one to end.
+        if self.state.is_opening() {
+            return Ok(());
+        }
+        self.state = State::Opening;
+        let socket = self.open()?;
+        self.state = State::Open(socket);
         Ok(())
     }
diff --git a/clients/rust/net/tests/pair.rs b/clients/rust/net/tests/pair.rs
index 1b0c9de..4e8d0a2 100644
--- a/clients/rust/net/tests/pair.rs
+++ b/clients/rust/net/tests/pair.rs
@@ -88,6 +88,14 @@ fn pairs_once() {
     assert!(pairing.is_open());
 }
+
+#[test]
+fn two_reconnects_open_one_socket() {
+    let mut pairing = stub_pairing();
+    pairing.reconnect().unwrap();
+    pairing.reconnect().unwrap();
+    assert_eq!(pairing.sockets(), 1);
+}
`;

function filesOf(diff: string): GitFile[] {
  const files: GitFile[] = [];
  for (const line of diff.split("\n")) {
    const head = / b\/(.*)$/.exec(line);
    if (line.startsWith("diff --git ") && head) files.push({ path: head[1], status: "modified", added: 0, removed: 0 });
    else if (files.length && line.startsWith("+") && !line.startsWith("+++")) files[files.length - 1].added! += 1;
    else if (files.length && line.startsWith("-") && !line.startsWith("---")) files[files.length - 1].removed! += 1;
  }
  return files;
}

export const MOCK_PROVIDERS: Provider[] = [
  {
    id: "kestrel",
    harness: true,
    available: true,
    models: ["large-4", "medium-4", "small-4"],
    modelInfo: [
      { id: "large-4", displayName: "Kestrel Large 4", subscription: true, contextWindow: 1_000_000, effortLevels: ["low", "medium", "high", "max"], defaultEffort: "high" },
      { id: "medium-4", displayName: "Kestrel Medium 4", subscription: true, contextWindow: 400_000, effortLevels: ["low", "medium", "high"], defaultEffort: "medium" },
      { id: "small-4", displayName: "Kestrel Small 4", subscription: true, contextWindow: 200_000, effortLevels: [], defaultEffort: null },
    ],
  },
  {
    id: "orrery",
    harness: true,
    available: true,
    models: ["pro-2", "flash-2"],
    modelInfo: [
      { id: "pro-2", displayName: "Orrery Pro 2", subscription: true, contextWindow: 1_000_000, effortLevels: ["minimal", "low", "medium", "high"], defaultEffort: "medium" },
      { id: "flash-2", displayName: "Orrery Flash 2", subscription: true, contextWindow: 1_000_000, effortLevels: [], defaultEffort: null },
    ],
  },
  {
    id: "tessera",
    harness: false,
    available: true,
    models: ["code-3", "code-mini"],
    modelInfo: [
      { id: "code-3", displayName: "Tessera Code 3", subscription: false, contextWindow: 256_000, effortLevels: ["low", "high"], defaultEffort: "low" },
      { id: "code-mini", displayName: "Tessera Code Mini", subscription: false, contextWindow: 128_000, effortLevels: [], defaultEffort: null },
    ],
  },
  {
    id: "local",
    harness: false,
    available: true,
    models: ["halcyon-14b"],
    modelInfo: [{ id: "halcyon-14b", displayName: "Halcyon 14B", subscription: false, contextWindow: 32_000, effortLevels: [], defaultEffort: null }],
  },
  { id: "lumen", harness: true, available: false, models: [], modelInfo: [] },
  { id: "fake", harness: false, available: true, models: ["echo"], modelInfo: [] },
];

export const MOCK_LINK =
  "helyx-pair:1:" +
  btoa(JSON.stringify({ a: "192.168.1.20:7878", t: "mock-token", p: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", k: "client", n: "studio", r: ["100.101.7.3:7878"] }))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");

/** The mock server. Each instance has its own fixtures. */
export class MockServer implements Bridge {
  readonly kind = "mock" as const;
  private listeners = new Set<(snapshot: Snapshot) => void>();
  private connected = false;
  private records: Record[] = [];
  private sessions = new Map<string, MockSession>();
  private followed: string | null = null;
  private outcomes: Outcome[] = [];
  private replies: WireReply[] = [];
  private worktrees: Worktree[] = [];
  private uncommitted = PAIRING_DIFF;
  private nextSend = 1;
  private now: () => number;
  private pace: number;
  private timers = new Set<ReturnType<typeof setTimeout>>();

  constructor(options: MockOptions = {}) {
    this.now = options.now ?? (() => Math.floor(Date.now() / 1000));
    this.pace = options.pace ?? 1;
    this.seed();
  }

  // The fixtures.

  private seed() {
    const now = this.now();
    const add = (r: Partial<Record> & Pick<Record, "session" | "title" | "cwd" | "project">, s: SessionState) => {
      this.records.push({
        prompt: r.title,
        model: s.model,
        status: "idle",
        parent: null,
        parentKind: null,
        activeAt: now - 600,
        labels: [],
        archived: false,
        createdAt: now - 86_400,
        updatedAt: now - 600,
        owner: "you",
        inbox: OPEN,
        ...r,
      });
      this.sessions.set(r.session, { state: s, cwd: r.cwd, checkpoints: [], resume: null });
    };

    const approval: Ask = {
      askId: "ask-approval",
      callId: "call-approval",
      tool: "bash",
      request: {
        type: "approval",
        text: "Run cargo test -p helyx-client-net",
        tool: "bash",
        provider: null,
        arguments: JSON.stringify({ command: "cargo test -p helyx-client-net pair", reason: "Check the reconnect fix against the stub server." }),
      },
    };
    add(
      { session: "s-pairing", title: "Fix the pairing race on reconnect", cwd: "/home/dev/helyx", project: "helyx", status: "waiting", activeAt: now - 40 },
      session(
        "kestrel/large-4",
        [
          say("user", "Two reconnects in a row open two sockets. Fix the race in the pairing code and add a test."),
          call("read", { path: "clients/rust/net/src/pair.rs" }),
          call("grep", { pattern: "fn reconnect" }),
          call("edit", { path: "clients/rust/net/src/pair.rs" }),
          call("edit", { path: "clients/rust/net/tests/pair.rs" }),
          say("assistant", "The second `reconnect` now returns while the first one is still opening. I added a test that calls it twice. I want to run the tests of the crate."),
          { type: "call", call: { type: "toolCall", id: "call-approval", name: "bash", arguments: approval.request.type === "approval" ? approval.request.arguments : "{}" }, result: null },
        ],
        { asks: [approval], answering: "ask-approval", running: true },
      ),
    );

    const form: Ask = {
      askId: "ask-form",
      callId: "call-form",
      tool: "ask_user",
      request: {
        type: "form",
        text: "Where should the triage state live?",
        questions: [
          {
            question: "Where should the triage state live?",
            header: "Store",
            multiSelect: false,
            options: [
              { label: "The Hub database", description: "One row for each record. Every client reads the same state." },
              { label: "The session file", description: "No new table, but a client must load the session to read it." },
            ],
          },
        ],
      },
    };
    add(
      { session: "s-store", title: "Pick the store for inbox triage", cwd: "/home/dev/site", project: "site", status: "waiting", activeAt: now - 300 },
      session(
        "orrery/pro-2",
        [say("user", "Plan the inbox triage feature. Ask me before you pick a store."), call("read", { path: "docs/features/hub.md" }), { type: "call", call: { type: "toolCall", id: "call-form", name: "ask_user", arguments: "{}" }, result: null }],
        { asks: [form], answering: "ask-form", running: true },
      ),
    );

    const secret: Ask = {
      askId: "ask-secret",
      callId: "call-secret",
      tool: "request_secret",
      request: { type: "secret", text: "WEBHOOK_SIGNING_KEY", label: "WEBHOOK_SIGNING_KEY", hint: "The signing key of the preview webhook, in the dashboard of the host.", delivery: "file" },
    };
    add(
      { session: "s-preview", title: "Deploy the preview of the docs site", cwd: "/home/dev/site", project: "site", status: "waiting", activeAt: now - 900 },
      session(
        "tessera/code-3",
        [say("user", "Deploy a preview of the docs site."), call("bash", { command: "npm run build" }), { type: "call", call: { type: "toolCall", id: "call-secret", name: "request_secret", arguments: "{}" }, result: null }],
        { asks: [secret], running: true },
      ),
    );

    add(
      { session: "s-ffi", title: "Expose checkpoints over the bindings", cwd: "/home/dev/helyx", project: "helyx", status: "running", activeAt: now - 18 },
      session(
        "kestrel/medium-4",
        [say("user", "Expose the checkpoint ops over the client bindings."), call("read", { path: "clients/rust/ffi/src/connection.rs" }), call("edit", { path: "clients/rust/ffi/src/connection.rs" }), call("bash", { command: "cargo test -p helyx-client-ffi" }, null)],
        { running: true, partial: message("assistant", "The three ops are in. I am running the tests of the crate") },
      ),
    );

    const docs = session("kestrel/large-4", [
      say("user", "Tighten the design doc of the phone app."),
      call("read", { path: "docs/features/helyx-ios-design.md" }),
      call("edit", { path: "docs/features/helyx-ios-design.md" }),
      say("assistant", "I cut the screen map to one tree and moved the gestures into one table.\n\n```text\nRootView\n└─ NavigationStack\n```"),
      say("user", "Add the touch targets."),
      call("edit", { path: "docs/features/helyx-ios-design.md" }),
      say("assistant", "Each control now has a touch area of `44 pt` or more. The Send square stays `32 pt`."),
    ]);
    add({ session: "s-docs", title: "Tighten the phone design doc", cwd: "/home/dev/helyx", project: "helyx", activeAt: now - 3_600, inbox: { ...OPEN, pinned: true } }, docs);
    this.sessions.get("s-docs")!.checkpoints = [
      { turnId: "turn-docs-1", refName: "refs/helyx/checkpoints/s-docs/turn-docs-1", sha: "4be01c2d", createdAt: (now - 7_200) * 1000 },
      { turnId: "turn-docs-2", refName: "refs/helyx/checkpoints/s-docs/turn-docs-2", sha: "9f2c41a7", createdAt: (now - 3_600) * 1000 },
    ];

    add(
      { session: "s-hero", title: "Rebuild the landing hero", cwd: "/home/dev/site", project: "site", activeAt: now - 7_200 },
      session("orrery/flash-2", [say("user", "Rebuild the landing hero with the new type scale."), call("edit", { path: "src/pages/index.astro" }), say("assistant", "Done. The hero uses the heading role at 22 pt.")]),
    );
    add(
      { session: "s-old", title: "Bump the lockfiles", cwd: "/home/dev/helyx", project: "helyx", activeAt: now - 172_800, inbox: { ...OPEN, state: "settled", settledAt: now - 86_400 } },
      session("kestrel/small-4", [say("user", "Bump the lockfiles."), say("assistant", "Bumped.")]),
    );
    add(
      { session: "s-later", title: "Profile the cold start", cwd: "/home/dev/helyx", project: "helyx", activeAt: now - 259_200, inbox: { ...OPEN, snoozedUntil: now + 86_400 } },
      session("kestrel/medium-4", [say("user", "Profile the cold start of the server.")]),
    );
    this.worktrees = [
      { path: "/home/dev/helyx", branch: "main", head: "3f2a1c0", dirty: 2, ahead: 0, behind: 0 },
      { path: "/home/dev/helyx/.worktrees/pairing-race", branch: "helyx/pairing-race", head: "9f2c41a", dirty: 2, ahead: 0, behind: 0 },
    ];
  }

  // The seam.

  addSnapshotListener(listener: (snapshot: Snapshot) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /** Stops every timer of the played turns. */
  dispose() {
    this.timers.forEach(clearTimeout);
    this.timers.clear();
  }

  snapshot(): Snapshot {
    const followed = this.followed ? this.sessions.get(this.followed) : undefined;
    return {
      line: this.connected ? "Connected to studio" : "Not connected",
      followLine: null,
      followed: this.followed,
      live: [],
      records: this.connected ? this.records.map((r) => ({ ...r, inbox: { ...r.inbox } })) : [],
      recordsMore: false,
      recordsFeed: this.connected,
      saved: [],
      savedNext: null,
      requests: [],
      outcomes: this.outcomes,
      session: followed ? (JSON.parse(JSON.stringify(followed.state)) as SessionState) : null,
      providers: this.connected ? MOCK_PROVIDERS : [],
      worktrees: this.connected ? this.worktrees : [],
      replies: this.replies,
    };
  }

  private emit() {
    const snapshot = this.snapshot();
    this.outcomes = [];
    this.replies = [];
    this.listeners.forEach((l) => l(snapshot));
  }

  private later(fn: () => void, ms: number) {
    const timer = setTimeout(() => {
      this.timers.delete(timer);
      fn();
      this.emit();
    }, ms * this.pace);
    this.timers.add(timer);
  }

  /** Numbers a send, applies it after a short wait, and reports its outcome. */
  private op(apply: (send: number) => WireReply | string | void, ms = 120): Promise<number> {
    const send = this.nextSend++;
    this.later(() => {
      if (!this.connected) {
        this.outcomes.push({ send, outcome: { type: "failed", reason: "the connection is not open" } });
        return;
      }
      const result = apply(send);
      if (typeof result === "string") {
        this.outcomes.push({ send, outcome: { type: "failed", reason: result } });
        return;
      }
      if (result) this.replies.push(result);
      this.outcomes.push({ send, outcome: { type: "ok" } });
    }, ms);
    return Promise.resolve(send);
  }

  private command(apply: () => void): Promise<void> {
    this.later(apply, 40);
    return Promise.resolve();
  }

  private record(id: string) {
    return this.records.find((r) => r.session === id);
  }

  private setStatus(id: string, status: Status) {
    const r = this.record(id);
    if (r) {
      r.status = status;
      r.activeAt = this.now();
      r.inbox = { ...r.inbox, state: status === "running" ? "working" : status === "waiting" ? "waiting" : r.inbox.state === "settled" ? "settled" : "active" };
    }
  }

  connectLocal(address: string, port: number): Promise<void> {
    if (!address.trim() || !(port > 0 && port < 65536)) return Promise.reject(new Error("the address is not an IP address"));
    return this.command(() => {
      this.connected = true;
    });
  }

  connectPair(link: string): Promise<string> {
    const parsed = parsePairLink(link);
    if (!parsed.ok) return Promise.reject(new Error(parsed.reason));
    return this.command(() => {
      this.connected = true;
    }).then(() => parsed.value.name);
  }

  connectPaired(): Promise<void> {
    return this.command(() => {
      this.connected = true;
    });
  }

  disconnect(): Promise<void> {
    this.connected = false;
    this.followed = null;
    this.emit();
    return Promise.resolve();
  }

  forgetPairing(): Promise<void> {
    return Promise.resolve();
  }

  pairingName(link: string): Promise<string> {
    const parsed = parsePairLink(link);
    return parsed.ok ? Promise.resolve(parsed.value.name) : Promise.reject(new Error(parsed.reason));
  }

  follow(id: string): Promise<void> {
    return this.command(() => {
      this.followed = id;
    });
  }

  liveSessions = () => this.command(() => {});
  savedSessions = () => this.command(() => {});
  becameActive = () =>
    this.command(() => {
      this.connected = true;
    });

  startSession(cwd: string) {
    return this.startSessionWith(cwd, null, null);
  }

  startSessionWith(cwd: string, model: string | null, _worktree: NewWorktree | null = null): Promise<number> {
    return this.op(() => {
      const id = nextId("s");
      const parts = cwd.split("/").filter(Boolean);
      this.records.unshift({
        session: id,
        title: "",
        prompt: "",
        cwd,
        model: model ?? "kestrel/large-4",
        status: "idle",
        parent: null,
        parentKind: null,
        activeAt: this.now(),
        project: parts[parts.length - 1] ?? null,
        labels: [],
        archived: false,
        createdAt: this.now(),
        updatedAt: this.now(),
        owner: "you",
        inbox: OPEN,
      });
      this.sessions.set(id, { state: session(model ?? "kestrel/large-4", []), cwd, checkpoints: [], resume: null });
      this.followed = id;
    });
  }

  resumeSession(id: string) {
    return this.op(() => {
      this.followed = id;
    });
  }

  resumeFolder(cwd: string) {
    return this.op(() => {
      const r = this.records.find((x) => x.cwd === cwd);
      if (!r) return "no session in this folder";
      this.followed = r.session;
    });
  }

  prompt(id: string, body: string): Promise<number> {
    return this.op(() => {
      const s = this.sessions.get(id);
      if (!s) return "unknown session";
      if (body.includes("/fail")) return "the server refused the prompt";
      const r = this.record(id);
      if (r && !r.title) r.title = body.split("\n")[0].slice(0, 60);
      s.state.rows.push(say("user", body));
      this.play(id);
    });
  }

  /** Plays one short turn: two tools, a stream, and a checkpoint. */
  private play(id: string) {
    const s = this.sessions.get(id)!;
    s.state.running = true;
    s.state.outcome = null;
    this.setStatus(id, "running");
    this.later(() => s.state.rows.push(call("read", { path: "src/shell/Composer.tsx" })), 500);
    this.later(() => s.state.rows.push(call("edit", { path: "src/shell/Composer.tsx" })), 1_100);
    this.later(() => (s.state.partial = message("assistant", "I changed the composer so")), 1_700);
    this.later(() => this.finish(id, "I changed the composer so the Send square turns into Stop while a turn runs."), 2_400);
  }

  private finish(id: string, body: string) {
    const s = this.sessions.get(id);
    if (!s) return;
    s.state.partial = null;
    s.state.running = false;
    s.state.outcome = { type: "done" };
    s.state.rows.push(say("assistant", body));
    const turn = nextId("turn");
    s.checkpoints.push({ turnId: turn, refName: `refs/helyx/checkpoints/${id}/${turn}`, sha: Math.random().toString(16).slice(2, 10).padEnd(8, "0"), createdAt: this.now() * 1000 });
    this.setStatus(id, "idle");
    const r = this.record(id);
    if (r && this.followed !== id) r.inbox = { ...r.inbox, unread: true };
  }

  private end(id: string, outcome: SessionState["outcome"]) {
    const s = this.sessions.get(id);
    if (!s) return;
    s.state.running = false;
    s.state.partial = null;
    s.state.asks = [];
    s.state.answering = null;
    s.state.outcome = outcome;
    s.resume = null;
    this.setStatus(id, "idle");
  }

  steer(id: string, body: string) {
    return this.op(() => {
      const s = this.sessions.get(id);
      if (!s?.state.running) return "no turn runs";
      s.state.notices.push(`Steer: ${body}`);
    });
  }

  followUp(id: string, body: string) {
    return this.op(() => {
      const s = this.sessions.get(id);
      if (!s) return "unknown session";
      s.state.queue = { ...s.state.queue, followUps: s.state.queue.followUps + 1 };
      this.later(() => {
        s.state.queue = { ...s.state.queue, followUps: Math.max(0, s.state.queue.followUps - 1) };
        s.state.rows.push(say("user", body));
        this.play(id);
      }, 3_000);
    });
  }

  abort(id: string) {
    return this.op(() => this.end(id, { type: "aborted" }));
  }

  stop(id: string) {
    return this.op(() => this.end(id, { type: "aborted" }));
  }

  setModel(id: string, model: string) {
    return this.setModelWithEffort(id, model, null);
  }

  setModelWithEffort(id: string, model: string, _effort: string | null = null): Promise<number> {
    return this.op(() => {
      const s = this.sessions.get(id);
      if (!s) return "unknown session";
      s.state.model = model;
      const r = this.record(id);
      if (r) r.model = model;
    });
  }

  pushRegister = () => this.op(() => {});
  pushUnregister = () => this.op(() => {});
  mobileHealth = () => this.op(() => {});
  mobileManifest = async (): Promise<number> => { throw new Error("No bundle on the demo server"); };
  // The demo server has no product extension: each custom op is unknown.
  invokeOp = (op: string) => this.op(() => `unknown_op: the op ${op} is not known`);
  setMode = () => this.op(() => {});

  compact(id: string) {
    return this.op(() => {
      this.sessions.get(id)?.state.notices.push("The context was compacted.");
    });
  }

  answer(id: string, askId: string, answer: AskAnswer): Promise<number> {
    return this.op(() => {
      const s = this.sessions.get(id);
      const ask = s?.state.asks.find((a) => a.askId === askId);
      if (!s || !ask) return "the ask is not open";
      s.state.asks = s.state.asks.filter((a) => a.askId !== askId);
      s.state.answering = s.state.asks.find((a) => a.request.type === "form" || a.request.type === "approval")?.askId ?? null;
      const row = s.state.rows.find((r) => r.type === "call" && r.call.type === "toolCall" && r.call.id === ask.callId);
      const refused = answer.type === "cancel" || (answer.type === "approval" && !answer.allow);
      if (row && row.type === "call") row.result = message("toolResult", refused ? "refused" : "ok", { toolCallId: ask.callId, toolName: ask.tool, isError: refused });
      if (refused) {
        this.end(id, { type: "aborted" });
        return;
      }
      this.setStatus(id, "running");
      this.later(() => this.finish(id, "Thanks. The tests pass, and the change is ready to commit."), 1_200);
    });
  }

  organizeSession(id: string, action: OrganizeAction): Promise<number> {
    return this.op(() => {
      const r = this.record(id);
      if (!r) return "unknown session";
      const inbox = { ...r.inbox };
      switch (action.type) {
        case "pin":
          inbox.pinned = true;
          break;
        case "unpin":
          inbox.pinned = false;
          break;
        case "snooze":
          inbox.snoozedUntil = action.until;
          break;
        case "unsnooze":
          inbox.snoozedUntil = null;
          break;
        case "settle":
          inbox.settledAt = this.now();
          inbox.state = "settled";
          break;
        case "reopen":
          inbox.settledAt = null;
          inbox.archivedAt = null;
          inbox.state = "active";
          break;
        case "archive":
          inbox.archivedAt = this.now();
          inbox.state = "archived";
          break;
        case "markRead":
          inbox.unread = false;
          break;
      }
      r.inbox = inbox;
    }, 60);
  }

  listProviders = () => this.op(() => {});

  listWorktrees(): Promise<void> {
    return this.command(() => {});
  }

  removeWorktree(path: string) {
    return this.op(() => {
      this.worktrees = this.worktrees.filter((w) => w.path !== path);
    });
  }

  gitDiff(): Promise<number> {
    return this.op((send) => ({ type: "gitDiff", send, diff: this.uncommitted, truncated: false, files: filesOf(this.uncommitted) }), 200);
  }

  gitCommit(cwd: string, msg: string): Promise<number> {
    return this.op(() => {
      if (!msg.trim()) return "the commit message is empty";
      if (!this.uncommitted) return "nothing to commit";
      this.uncommitted = "";
      this.worktrees = this.worktrees.map((w) => (cwd.startsWith(w.path) ? { ...w, dirty: 0, ahead: (w.ahead ?? 0) + 1 } : w));
      return { type: "gitCommit", sha: "c0ffee1d" };
    }, 300);
  }

  gitPush(cwd: string): Promise<number> {
    return this.op(() => {
      this.worktrees = this.worktrees.map((w) => (cwd.startsWith(w.path) ? { ...w, ahead: 0 } : w));
      return { type: "gitPush", output: "To studio:helyx.git\n   3f2a1c0..c0ffee1  helyx/pairing-race -> helyx/pairing-race" };
    }, 400);
  }

  searchSessions(query: string): Promise<number> {
    return this.op(() => {
      const words = query.toLowerCase().split(/\s+/).filter(Boolean);
      const hits = this.records
        .filter((r) => words.every((w) => `${r.title} ${r.prompt}`.toLowerCase().includes(w)))
        .map((r) => ({ id: r.session, cwd: r.cwd, model: r.model, mtime: r.activeAt, snippet: r.prompt }));
      return { type: "sessionsSearch", hits };
    }, 150);
  }

  aside(_id: string, question: string): Promise<number> {
    return this.op(() => ({ type: "aside", text: `An aside does not change the thread. To "${question.trim()}": the reconnect guard lives in pair.rs, line 42.` }), 600);
  }

  handoff(id: string, goal: string | null): Promise<number> {
    return this.op(() => ({ type: "handoff", prompt: `Go on from the thread ${id}${goal ? ` and focus on: ${goal}` : ""}.`, sourceSession: id }), 600);
  }

  checkpointsList(id: string): Promise<number> {
    return this.op((send) => ({ type: "checkpointsList", send, checkpoints: [...(this.sessions.get(id)?.checkpoints ?? [])].reverse() }));
  }

  checkpointsDiff(): Promise<number> {
    return this.op((send) => ({ type: "checkpointsDiff", send, diff: PAIRING_DIFF, truncated: false }));
  }

  checkpointsRestore(id: string, turnId: string): Promise<number> {
    return this.op(() => {
      if (!this.sessions.get(id)?.checkpoints.some((c) => c.turnId === turnId)) return "no such checkpoint";
      return { type: "checkpointsRestore", turnId };
    });
  }

  voiceTranscribe(audioBase64: string): Promise<number> {
    return this.op(() => (audioBase64 ? { type: "transcript", text: "Run the tests again and fix the failure." } : "the audio is empty"), 500);
  }
}

export function createMockBridge(options?: MockOptions): MockServer {
  return new MockServer(options);
}
