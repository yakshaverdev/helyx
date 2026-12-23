// Browser Preview Mode: an in-memory Helyx server with realistic threads, so
// the whole UI runs and can be checked in any browser without Tauri. All data
// here is demo data.

import type { Bridge } from "./bridge";
import { InvokeError } from "./invoke";
import { parseUnifiedDiff } from "./diff";
import { parsePairLink, validPeerName } from "./pairing";
import type {
  Ask,
  Checkpoint,
  DesktopState,
  GitDiff,
  Inbox,
  Message,
  OrganizeAction,
  PairedPeer,
  SessionView,
  Thread,
  UiBlock,
  WorkspaceFacts,
} from "./types";

const now = () => Math.floor(Date.now() / 1000);
const delay = (ms: number) => new Promise((r) => setTimeout(r, ms));

const ROOT = "/Users/dev/code";
const PROJECTS = ["helyx", "ledger-api", "field-notes"].map((name) => ({ id: `${ROOT}/${name}`, name }));

const CHECKPOINT_EX = `diff --git a/lib/helyx/checkpoint.ex b/lib/helyx/checkpoint.ex
index 3f2a1c0..8b9d4e2 100644
--- a/lib/helyx/checkpoint.ex
+++ b/lib/helyx/checkpoint.ex
@@ -38,5 +38,12 @@ defmodule Helyx.Checkpoint
   @doc "Restores the files of a turn, the conversation, or both."
-  def restore(%Turn{} = turn) do
-    Git.reset!(turn.ref)
+  def restore(%Turn{} = turn, scope \\\\ :files_and_conversation)
+
+  def restore(%Turn{ref: ref} = turn, :files_and_conversation) do
+    with :ok <- Git.reset(ref),
+         :ok <- Session.rewind(turn.session, turn.seq) do
+      {:ok, turn}
+    end
   end
 
+  def restore(%Turn{} = turn, :conversation),
+    do: Session.rewind(turn.session, turn.seq)
@@ -71,3 +76,5 @@ defp ref_name(turn)
   defp ref_name(%Turn{session: id, seq: seq}),
-    do: "refs/helyx/#{id}/#{seq}"
+    do: "refs/helyx/checkpoints/#{id}/#{seq}"
 
+  defp short(ref), do: binary_part(ref, 0, 7)
`;

const SESSION_EX = `diff --git a/lib/helyx/session.ex b/lib/helyx/session.ex
index 4444444..5555555 100644
--- a/lib/helyx/session.ex
+++ b/lib/helyx/session.ex
@@ -212,3 +212,6 @@ def handle_call({:rewind, seq}, _from, state)
   def handle_call({:rewind, seq}, _from, state) do
-    {:reply, :ok, drop_after(state, seq)}
+    case state.turn do
+      nil -> {:reply, :ok, drop_after(state, seq)}
+      _open -> {:reply, {:error, :turn_open}, state}
+    end
   end
`;

const CHECKPOINT_TEST = `diff --git a/test/helyx/checkpoint_test.exs b/test/helyx/checkpoint_test.exs
new file mode 100644
index 0000000..a1b2c3d
--- /dev/null
+++ b/test/helyx/checkpoint_test.exs
@@ -0,0 +1,5 @@
+test "restore/2 with :conversation keeps the files", %{turn: turn} do
+  File.write!(turn.cwd <> "/note.md", "kept")
+  assert :ok = Checkpoint.restore(turn, :conversation)
+  assert File.read!(turn.cwd <> "/note.md") == "kept"
+end
`;

const WORK_DIFF = CHECKPOINT_EX + SESSION_EX + CHECKPOINT_TEST;
const BRANCH_DIFF =
  WORK_DIFF +
  `diff --git a/docs/features/turn-record.md b/docs/features/turn-record.md
index 1111111..2222222 100644
--- a/docs/features/turn-record.md
+++ b/docs/features/turn-record.md
@@ -40,3 +40,3 @@ Each turn has one record.
 
-A restore puts the files back.
+A restore puts back the files, the conversation, or both.
 
`;

function gitDiff(diff: string): GitDiff {
  return {
    diff,
    truncated: false,
    files: parseUnifiedDiff(diff).map((f) => ({
      path: f.path,
      status: f.removed === 0 && f.hunks[0]?.old_start === 0 ? "added" : "modified",
      added: f.added,
      removed: f.removed,
    })),
  };
}

function diffBlock(diff: string): UiBlock {
  const [file] = parseUnifiedDiff(diff);
  return { kind: "diff", text: `diff: ${file.path}`, path: file.path, added: file.added, removed: file.removed, hunks: file.hunks };
}

type Seed = Pick<Thread, "session" | "title"> & {
  project?: string;
  inbox?: Partial<Inbox>;
  facts?: Partial<WorkspaceFacts>;
} & Partial<Pick<Thread, "status" | "model" | "active_at" | "parent">>;

function user(id: string, text: string): Message {
  return { id, role: "user", content: [{ type: "text", text }] };
}

function assistant(id: string, text: string, calls: { id: string; name: string; args: Record<string, unknown> }[] = []): Message {
  return {
    id,
    role: "assistant",
    content: [
      ...(text ? [{ type: "text" as const, text }] : []),
      ...calls.map((c) => ({ type: "tool_call" as const, id: c.id, name: c.name, arguments: c.args })),
    ],
  };
}

function result(id: string, callId: string, name: string, text: string, ui_blocks?: UiBlock[], is_error = false): Message {
  return { id, role: "tool_result", tool_call_id: callId, tool_name: name, is_error, content: [{ type: "text", text }], ui_blocks };
}

/** One assistant message with its tool calls, and one result for each call. */
function work(prefix: string, text: string, calls: [name: string, args: Record<string, unknown>, output: string, blocks?: UiBlock[]][]): Message[] {
  return [
    assistant(`${prefix}-a`, text, calls.map(([name, args], i) => ({ id: `${prefix}-c${i}`, name, args }))),
    ...calls.map(([name, , output, blocks], i) => result(`${prefix}-r${i}`, `${prefix}-c${i}`, name, output, blocks)),
  ];
}

function view(session: string, messages: Message[], extra: Partial<SessionView> = {}): SessionView {
  return {
    session,
    messages,
    turn: null,
    asks: [],
    queue: { steers: 0, follow_ups: 0 },
    model: "kestrel/large-4",
    effort: "High",
    modes: { permission: "supervised", interaction: "default" },
    usage: { context_tokens: 152_000, context_window: 400_000 },
    durations: {},
    ...extra,
  };
}

const REGIONS_TS = `/** The six named regions of the shell. */
export const REGIONS = [
  "stageView",
  "threadFacets",
  "contextStrip",
  "inspector",
  "settings",
  "commands",
] as const;

export type Region = (typeof REGIONS)[number];

/** A region with no contribution draws nothing. */
export function isEmpty(reg: Registry, region: Region) {
  return reg[region].length === 0;
}`;

const PLAN_STEPS = [
  "Name the six regions in one module",
  "Move the diff drawer to an Inspector contribution",
  "Make an empty region draw nothing",
  "Test the shell with zero contributions",
  "Delete the four old slot types",
];

const plan = (done: number): UiBlock => ({ kind: "plan", text: "plan", steps: PLAN_STEPS.map((text, i) => ({ text, done: i < done })) });

const STREAM = [
  "The registry now returns an empty list for a region with no contribution, ",
  "and the shell draws no frame for it. ",
  "I removed the three placeholder headers that showed in the bare shell.\n\n",
  "```ts\nexport function isEmpty(reg: Registry, region: Region) {\n  return reg[region].length === 0;\n}\n```\n\n",
  "The new test mounts the shell with zero contributions and checks each region:\n\n",
  "- `Inspector` draws no card and no titlebar toggle.\n",
  "- `Context strip` draws no row under the composer.\n",
  "- `Stage view` adds no item to the sidebar.\n\n",
  "I am running the suite now.",
];

function seed(): { threads: Thread[]; facts: Record<string, WorkspaceFacts>; views: Map<string, SessionView> } {
  const t = now();
  const helyx = PROJECTS[0].id;
  const ledger = PROJECTS[1].id;
  const notes = PROJECTS[2].id;
  const seeds: Seed[] = [
    { session: "s-regions", title: "Split the shell into six regions", project: helyx, status: "running", active_at: t - 5, facts: { branch: "wt/shell-regions", dirty: 3 }, inbox: { state: "working" } },
    { session: "s-pairing", title: "Fix auth race in pairing", project: helyx, status: "waiting", active_at: t - 120, facts: { branch: "wt/pairing-race", dirty: 2 }, inbox: { state: "waiting" } },
    { session: "s-checkpoints", title: "Wire turn checkpoints", project: helyx, active_at: t - 3_600, facts: { branch: "wt/turn-checkpoints", dirty: 3 }, inbox: { unread: true } },
    { session: "s-replay", title: "Replay ring bounds", project: helyx, active_at: t - 3 * 3_600, facts: { branch: "wt/replay-ring" }, inbox: { pinned: true } },
    { session: "s-oauth", title: "OAuth callback retries", project: ledger, model: "orrery/flash-2", active_at: t - 86_400, facts: { branch: "main", worktree: false } },
    { session: "s-secrets", title: "Rotate webhook secrets", project: ledger, status: "waiting", active_at: t - 540, facts: { branch: "wt/rotate-secrets" }, inbox: { state: "waiting" } },
    { session: "s-store", title: "Pick a store for usage metrics", project: ledger, model: "orrery/pro-2", status: "waiting", active_at: t - 900, facts: { branch: "wt/usage-store" }, inbox: { state: "waiting" } },
    { session: "s-settlement", title: "Document the settlement job", project: ledger, active_at: t - 2 * 86_400, facts: { branch: "wt/settlement-docs" } },
    { session: "s-notebooks", title: "Import 2025 notebooks", project: notes, model: "local/halcyon-14b", active_at: t - 4 * 86_400, facts: { branch: "wt/import-2025" } },
    { session: "s-snooze1", title: "Upgrade the release workflow", project: helyx, active_at: t - 5 * 86_400, facts: { branch: "wt/release-flow" }, inbox: { snoozed_until: t + 86_400 } },
    { session: "s-snooze2", title: "Audit the webhook retries", project: ledger, active_at: t - 6 * 86_400, facts: { branch: "wt/webhook-audit" }, inbox: { snoozed_until: t + 3 * 86_400 } },
    { session: "s-old1", title: "Bump the HTTP client", project: ledger, active_at: t - 8 * 86_400, facts: { branch: "main", worktree: false }, inbox: { state: "settled", settled_at: t - 7 * 86_400 } },
    { session: "s-old2", title: "Flaky reconnect test", project: helyx, active_at: t - 9 * 86_400, facts: { branch: "wt/reconnect-test" }, inbox: { state: "settled", settled_at: t - 8 * 86_400 } },
    { session: "s-old3", title: "Index the 2024 notebooks", project: notes, active_at: t - 12 * 86_400, facts: { branch: "wt/index-2024" }, inbox: { state: "settled", settled_at: t - 11 * 86_400 } },
    { session: "s-sub1", title: "Find every call site of the old slots", project: helyx, status: "running", active_at: t - 20, parent: { session: "s-regions", kind: "child" }, facts: { branch: "wt/shell-regions" }, inbox: { state: "working" } },
    { session: "s-sub2", title: "Review the zero-contribution test", project: helyx, active_at: t - 200, parent: { session: "s-regions", kind: "child" }, facts: { branch: "wt/shell-regions" } },
  ];

  const facts: Record<string, WorkspaceFacts> = {};
  const threads = seeds.map((s): Thread => {
    const worktree = s.facts?.worktree ?? true;
    facts[s.session] = {
      cwd: worktree ? `${s.project}/.worktrees/${(s.facts?.branch ?? "wt/x").replace("wt/", "")}` : s.project!,
      branch: s.facts?.branch ?? "main",
      worktree,
      dirty: s.facts?.dirty ?? 0,
    };
    return {
      session: s.session,
      title: s.title,
      project: s.project ?? null,
      parent: s.parent ?? null,
      model: s.model ?? "kestrel/large-4",
      status: s.status ?? "idle",
      active_at: s.active_at ?? t - 600,
      inbox: { pinned: false, snoozed_until: null, settled_at: null, archived_at: null, state: "active", unread: false, ...s.inbox },
    };
  });

  const views = new Map<string, SessionView>();

  views.set(
    "s-regions",
    view(
      "s-regions",
      [
        user("g1", "Split the desktop shell into the six named regions. Move the diff drawer behind an Inspector contribution."),
        ...work("g2", "", [
          ["read", { path: "clients/desktop/src/shell/slots.ts" }, "// The 4 extension slots of the bare shell…"],
          ["grep", { pattern: "drawerTabs" }, "src/App.tsx:479\nsrc/shell/slots.ts:92"],
          ["read", { path: "clients/desktop/src/App.tsx" }, "export function App() {…}"],
          ["write", { path: "clients/desktop/src/shell/regions.ts" }, REGIONS_TS, [plan(2)]],
          ["edit", { path: "clients/desktop/src/shell/codingAgent.tsx" }, "Edited clients/desktop/src/shell/codingAgent.tsx"],
          ["edit", { path: "clients/desktop/src/App.tsx" }, "Edited clients/desktop/src/App.tsx"],
          ["bash", { command: "npm run typecheck" }, "> helyx-code@0.1.0 typecheck\n> tsc --noEmit\n"],
        ]),
        assistant(
          "g3",
          "The shell now has six named regions in `clients/desktop/src/shell/regions.ts`. The diff drawer is one Inspector contribution of Helyx Code. The bare shell does not know that it exists.\n\n- `Stage view`, `Thread facets`, `Context strip`, `Inspector`, `Settings`, `Commands`\n- A contribution is data first. Only `Stage view` and the Inspector detail take a component.",
        ),
        user("g4", "Good. Now make a region with no contribution render nothing, and add a test."),
        assistant("g5-a", "", [
          { id: "g5-c0", name: "read", args: { path: "clients/desktop/src/shell/regions.ts" } },
          { id: "g5-c1", name: "grep", args: { pattern: "isEmpty\\(" } },
          { id: "g5-c2", name: "edit", args: { path: "clients/desktop/src/shell/regions.ts" } },
          { id: "g5-c3", name: "bash", args: { command: "npm test -- regions" } },
        ]),
        result("g5-r0", "g5-c0", "read", REGIONS_TS),
        result("g5-r1", "g5-c1", "grep", "src/shell/regions.ts:14"),
        result("g5-r2", "g5-c2", "edit", "Edited clients/desktop/src/shell/regions.ts", [plan(3)]),
      ],
      { turn: { id: "turn-regions-2", partial: null, elapsed_ms: 18_000 }, durations: { g1: 42_000 }, usage: { context_tokens: 152_000, context_window: 400_000 } },
    ),
  );

  const pairingAsk: Ask = {
    ask_id: "ask-pairing",
    call_id: "p3-c0",
    tool: "bash",
    request: {
      kind: "approval",
      text: "A shell loop is outside the rules of this permission mode. It runs in wt/pairing-race and changes no file.",
      tool: "bash",
      provider: null,
      arguments: "for i in $(seq 1 200); do mix test test/helyx/pairing_test.exs --seed $i || break; done",
    },
  };
  views.set(
    "s-pairing",
    view(
      "s-pairing",
      [
        user("p1", "Two phones that pair at the same moment sometimes both get the token. Find the race and fix it."),
        ...work("p2", "", [
          ["read", { path: "plugins/bundled/lib/helyx/pairing.ex" }, "defmodule Helyx.Pairing do…"],
          ["grep", { pattern: "claim_code" }, "plugins/bundled/lib/helyx/pairing.ex:41"],
          ["edit", { path: "plugins/bundled/lib/helyx/pairing.ex" }, "Edited plugins/bundled/lib/helyx/pairing.ex"],
          ["edit", { path: "plugins/bundled/test/helyx/pairing_test.exs" }, "Edited plugins/bundled/test/helyx/pairing_test.exs"],
        ]),
        assistant(
          "p3",
          "The race is in `claim_code/2`. Two calls read the code as unclaimed before the first call writes. I moved the read and the write into one `GenServer.call`, and I added a test that claims one code from 50 tasks.\n\nI want to run the pairing tests 200 times with different seeds to make sure the fix holds.",
          [{ id: "p3-c0", name: "bash", args: { command: pairingAsk.request.kind === "approval" ? pairingAsk.request.arguments : "" } }],
        ),
      ],
      { asks: [pairingAsk], turn: { id: "turn-pairing-1", partial: null, elapsed_ms: 72_000 } },
    ),
  );

  views.set(
    "s-secrets",
    view(
      "s-secrets",
      [
        user("w1", "Rotate the webhook signing key for ledger-api and update the staging config."),
        ...work("w2", "", [
          ["read", { path: "config/runtime.exs" }, "import Config…"],
          ["grep", { pattern: "WEBHOOK_SIGNING_KEY" }, "config/runtime.exs:18"],
          ["edit", { path: "config/runtime.exs" }, "Edited config/runtime.exs"],
        ]),
        assistant("w3", "The config now reads the key from the server keychain and accepts the old key for 24 hours. I need the new key value to finish.", [
          { id: "w3-c0", name: "request_secret", args: { label: "WEBHOOK_SIGNING_KEY", delivery: "file" } },
        ]),
      ],
      {
        turn: { id: "turn-secrets-1", partial: null, elapsed_ms: 24_000 },
        asks: [
          {
            ask_id: "ask-secret",
            call_id: "w3-c0",
            tool: "request_secret",
            request: { kind: "secret", text: "secret: WEBHOOK_SIGNING_KEY", label: "WEBHOOK_SIGNING_KEY", hint: "For ledger-api staging. The value goes to a file that only the agent process reads. The model does not see it.", delivery: "file" },
          },
        ],
      },
    ),
  );

  views.set(
    "s-store",
    view("s-store", [user("d1", "We need to store usage metrics for each request. Propose a store and wire it in.")], {
      model: "orrery/pro-2",
      effort: "High",
      modes: { permission: "supervised", interaction: "plan" },
      turn: { id: "turn-store-1", partial: null, elapsed_ms: 9_000 },
      asks: [
        {
          ask_id: "ask-form",
          call_id: "d2-c0",
          tool: "question",
          request: {
            kind: "form",
            text: "Two choices before I plan the store",
            questions: [
              {
                header: "Store",
                question: "Where do the usage metrics live?",
                multi_select: false,
                options: [
                  { label: "SQLite", description: "The file of the server. No new service." },
                  { label: "Postgres", description: "The database of ledger-api. Needs a migration." },
                  { label: "A column store", description: "Best for large volumes. A new service." },
                ],
              },
              {
                header: "Keep",
                question: "Which dimensions do you need?",
                multi_select: true,
                options: [
                  { label: "Model", description: "The provider and the model ref." },
                  { label: "Tokens", description: "Input, output, and cache tokens." },
                  { label: "Cost", description: "The cost at the time of the call." },
                ],
              },
            ],
          },
        },
      ],
    }),
  );

  views.set(
    "s-checkpoints",
    view(
      "s-checkpoints",
      [
        user("k1", "Let a turn restore its files, its conversation, or both. Refuse while a turn is open."),
        ...work("k2", "", [
          ["read", { path: "lib/helyx/checkpoint.ex" }, "defmodule Helyx.Checkpoint do…"],
          ["read", { path: "lib/helyx/session.ex" }, "defmodule Helyx.Session do…"],
          ["edit", { path: "lib/helyx/checkpoint.ex" }, "Edited lib/helyx/checkpoint.ex", [diffBlock(CHECKPOINT_EX), plan(5)]],
          ["edit", { path: "lib/helyx/session.ex" }, "Edited lib/helyx/session.ex", [diffBlock(SESSION_EX)]],
          ["write", { path: "test/helyx/checkpoint_test.exs" }, "Wrote 5 lines", [diffBlock(CHECKPOINT_TEST)]],
          ["bash", { command: "mix test test/helyx/checkpoint_test.exs" }, "..............\n\nFinished in 0.4 seconds\n14 tests, 0 failures"],
        ]),
        assistant(
          "k3",
          "`Checkpoint.restore/2` now takes a scope. The default restores the files and the conversation. `:conversation` keeps the files. A session with an open turn answers `{:error, :turn_open}`.\n\nThe change is in `lib/helyx/checkpoint.ex` and `lib/helyx/session.ex`. 14 tests pass.",
        ),
      ],
      { durations: { k1: 125_000 }, usage: { context_tokens: 88_000, context_window: 400_000 } },
    ),
  );

  views.set(
    "s-replay",
    view(
      "s-replay",
      [
        user("y1", "What bounds the replay ring, and what does a client get when it falls behind?"),
        ...work("y2", "", [
          ["read", { path: "docs/features/replay-ring.md" }, "# Replay ring…"],
          ["read", { path: "lib/helyx/session/ring.ex" }, "defmodule Helyx.Session.Ring do\n  @max_events 2_048\n  @max_bytes 4 * 1024 * 1024\nend"],
          ["grep", { pattern: "@max_events" }, "lib/helyx/session/ring.ex:2"],
        ]),
        assistant(
          "y3",
          "The ring holds the last 2,048 events of a session instance. A client that asks for a sequence number older than the ring gets a fresh snapshot, not an error.\n\n| Bound | Value | Where |\n|---|---|---|\n| Events held | 2,048 | `ring.ex` |\n| Bytes held | 4 MiB | `ring.ex` |\n| On overflow | Snapshot | `session.ex` |",
        ),
      ],
      { model: "kestrel/medium-4", effort: "Medium", durations: { y1: 11_000 }, usage: { context_tokens: 24_000, context_window: 200_000 } },
    ),
  );

  for (const th of threads) {
    if (views.has(th.session)) continue;
    const efforts: Record<string, string | null> = { "orrery/flash-2": "Low", "local/halcyon-14b": null };
    views.set(
      th.session,
      view(th.session, [user(`${th.session}-1`, `${th.title}.`), assistant(`${th.session}-2`, `Done: ${th.title.toLowerCase()}.`)], {
        model: th.model,
        effort: th.model in efforts ? efforts[th.model] : "High",
        durations: { [`${th.session}-1`]: 14_000 },
      }),
    );
  }
  return { threads, facts, views };
}

/** A link of the shape of `Helyx.Transport.WebSocket.Pairing`: `helyx-pair:1:` and the base64url of `{a, t, p, k, n}`. */
function mockPairLink(name: string): string {
  const token = Array.from({ length: 32 }, () => Math.floor(Math.random() * 256));
  const json = JSON.stringify({
    a: "192.168.1.20:4317",
    t: btoa(String.fromCharCode(...token)),
    p: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    k: "client",
    n: name,
  });
  return "helyx-pair:1:" + btoa(json).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function createMockBridge(): Bridge {
  const { threads, facts, views } = seed();
  const peers: PairedPeer[] = [
    { kind: "client", name: "iphone", created_at: now() - 12 * 86_400, connected: true },
    { kind: "client", name: "macbook", created_at: now() - 3 * 86_400, connected: false },
  ];
  const full = ["Low", "Medium", "High", "Max"];
  const mid = ["Low", "Medium", "High"];
  const state: DesktopState = {
    server: { kind: "starting" },
    active_server: { kind: "local" },
    paired_servers: [],
    providers: [
      {
        id: "kestrel",
        name: "Kestrel",
        harness: true,
        available: true,
        billing: "Subscription",
        limit: { text: "62% of weekly limit", reached: false },
        models: ["large-4", "medium-4", "small-4"],
        model_info: {
          "large-4": { name: "Kestrel Large 4", context_window: 400_000, efforts: full },
          "medium-4": { name: "Kestrel Medium 4", context_window: 200_000, efforts: mid },
          "small-4": { name: "Kestrel Small 4", context_window: 200_000 },
        },
      },
      {
        id: "orrery",
        name: "Orrery",
        harness: false,
        available: true,
        billing: "Pay per token",
        limit: { text: "$4.18 this month", reached: false },
        models: ["pro-2", "flash-2", "flash-lite"],
        model_info: {
          "pro-2": { name: "Orrery Pro 2", context_window: 1_000_000, efforts: ["Low", "High"] },
          "flash-2": { name: "Orrery Flash 2", context_window: 1_000_000, efforts: ["Off", "Low", "High"] },
          "flash-lite": { name: "Orrery Flash Lite", context_window: 128_000 },
        },
      },
      {
        id: "tessera",
        name: "Tessera",
        harness: true,
        available: true,
        billing: "Subscription",
        limit: { text: "Limit reached, resets 14:00", reached: true },
        models: ["code-3", "code-mini"],
        model_info: {
          "code-3": { name: "Tessera Code 3", context_window: 256_000, efforts: mid },
          "code-mini": { name: "Tessera Code Mini", context_window: 128_000 },
        },
      },
      {
        id: "local",
        name: "On this machine",
        harness: false,
        available: true,
        billing: "Free",
        limit: { text: "2 models loaded", reached: false },
        models: ["halcyon-14b", "finch-4b"],
        model_info: {
          "halcyon-14b": { name: "Halcyon 14B", context_window: 32_000 },
          "finch-4b": { name: "Finch 4B", context_window: 16_000 },
        },
      },
      { id: "lumen", name: "Lumen", harness: true, available: false, models: [], setup_command: "lumen auth login" },
      { id: "fake", harness: false, available: true, models: ["echo"] },
    ],
    projects: PROJECTS.map((p) => ({ ...p })),
    threads,
    followed: null,
    workspaces: {
      threads: facts,
      projects: Object.fromEntries(PROJECTS.map((p) => [p.id, { path: p.id, git: true }])),
      initial: PROJECTS[0].id,
    },
  };
  const stateListeners = new Set<(s: DesktopState) => void>();
  const committed = new Set<string>();
  let followed: string | null = null;
  let streamTimer: ReturnType<typeof setInterval> | null = null;
  const started = new Map<string, number>();

  const snapshot = () => {
    const v = followed ? views.get(followed) ?? null : null;
    if (v?.turn && started.has(v.session)) v.turn.elapsed_ms = Date.now() - started.get(v.session)!;
    state.followed = v;
    return structuredClone(state);
  };
  const emit = () => {
    const s = snapshot();
    stateListeners.forEach((l) => l(s));
  };
  const threadOf = (session: string) => state.threads.find((t) => t.session === session);
  const touch = (session: string, patch: Partial<Thread>) => {
    const t = threadOf(session);
    if (t) Object.assign(t, patch, { active_at: now() });
  };
  const lastPrompt = (v: SessionView) => [...v.messages].reverse().find((m) => m.role === "user")?.id ?? "";

  // The server comes up a moment after launch, like `helyx serve` would.
  setTimeout(() => {
    state.server = { kind: "connected", remote: null };
    emit();
  }, 300);

  function endTurn(session: string) {
    const v = views.get(session)!;
    if (!v.turn) return;
    if (v.turn.partial) v.messages.push(v.turn.partial);
    const key = lastPrompt(v);
    if (key) v.durations = { ...v.durations, [key]: Date.now() - (started.get(session) ?? Date.now()) };
    started.delete(session);
    v.turn = null;
    v.queue = { steers: 0, follow_ups: 0 };
    const t = threadOf(session)!;
    touch(session, { status: "idle", inbox: { ...t.inbox, state: "active", unread: followed !== session } });
  }

  function streamTurn(session: string, chunks: string[], elapsed = 0, hold = 0) {
    const v = views.get(session)!;
    const turnId = `turn-${Date.now()}`;
    const partial: Message = { id: `${turnId}-m`, role: "assistant", content: [{ type: "text", text: "" }] };
    v.turn = { id: turnId, partial, elapsed_ms: elapsed };
    started.set(session, Date.now() - elapsed);
    touch(session, { status: "running", inbox: { ...threadOf(session)!.inbox, state: "working" } });
    let i = 0;
    let held = 0;
    if (streamTimer) clearInterval(streamTimer);
    streamTimer = setInterval(() => {
      if (!v.turn) {
        clearInterval(streamTimer!);
        return;
      }
      if (i < chunks.length) {
        (partial.content[0] as { text: string }).text += chunks[i++];
      } else if (held++ >= hold) {
        clearInterval(streamTimer!);
        streamTimer = null;
        endTurn(session);
      }
      emit();
    }, 450);
  }

  const bridge: Bridge = {
    preview: true,
    async getSnapshot() {
      return snapshot();
    },
    async onState(handler) {
      stateListeners.add(handler);
      return () => stateListeners.delete(handler);
    },
    async onMenu() {
      return () => {};
    },
    async followSession(session) {
      followed = session;
      const t = threadOf(session);
      if (t) t.inbox.unread = false;
      const v = views.get(session);
      // The test run of this thread goes on for a while after the text ends.
      if (session === "s-regions" && v?.turn && !v.turn.partial) streamTurn(session, STREAM, v.turn.elapsed_ms, 60);
      emit();
    },
    async startSession(r) {
      await delay(250);
      const session = `s-${Date.now().toString(36)}`;
      const title = r.prompt.split("\n")[0].slice(0, 60) || "New thread";
      state.threads.push({
        session,
        title,
        project: r.project ?? null,
        parent: null,
        model: r.model,
        status: "idle",
        active_at: now(),
        inbox: { pinned: false, snoozed_until: null, settled_at: null, archived_at: null, state: "active", unread: false },
      });
      if (r.cwd) {
        const slug = title.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 28) || session;
        state.workspaces.threads[session] = {
          cwd: r.worktree ? `${r.cwd}/.worktrees/${slug}` : r.cwd,
          branch: r.worktree ? `wt/${slug}` : "main",
          worktree: !!r.worktree,
          dirty: 0,
        };
      }
      views.set(session, view(session, [user(`${session}-u`, r.prompt)], { model: r.model, effort: r.effort ?? null, modes: r.modes ?? {}, usage: null }));
      followed = session;
      emit();
      streamTurn(session, [
        "Sure. ",
        "Here is how I start:\n\n",
        "1. Read the relevant modules\n",
        "2. Write a failing test\n",
        "3. Make the change and run the suite\n\n",
        "This is **Browser Preview Mode**, so this answer is canned.",
      ]);
      return { session };
    },
    async resumeSession(session) {
      touch(session, { status: "idle" });
      emit();
    },
    async sendMessage(session, text, delivery) {
      await delay(200);
      if (delivery === "aside") {
        await delay(500);
        return { kind: "aside", answer: `A short answer from the utility model: **${text.slice(0, 80)}**. The turn goes on. Nothing here enters its context.` };
      }
      if (delivery === "handoff") {
        const t = threadOf(session);
        return {
          kind: "handoff",
          source_session: session,
          prompt: `Continue "${t?.title ?? session}" in a new thread.\n\n## Goal\n${text || "Finish the remaining work."}\n\n## Where we are\n- The change is made and the tests pass\n\n## Next\n- Review the diff\n- Commit and push the branch`,
        };
      }
      const v = views.get(session)!;
      v.messages.push(user(`m-${Date.now()}`, text));
      if (v.turn) {
        v.queue[delivery === "follow_up" ? "follow_ups" : "steers"]++;
        emit();
        return { kind: "queued" };
      }
      emit();
      streamTurn(session, ["Got it. ", "I am working on: ", text.slice(0, 120), "\n\nThis is a canned answer of **Browser Preview Mode**."]);
      return { kind: "queued" };
    },
    async answerAsk(session, askId, answer) {
      const v = views.get(session)!;
      const ask = v.asks.find((a) => a.ask_id === askId);
      v.asks = v.asks.filter((a) => a.ask_id !== askId);
      const t = threadOf(session)!;
      v.turn = null;
      started.delete(session);
      touch(session, { status: "idle", inbox: { ...t.inbox, state: "active" } });
      if (ask) {
        const denied = answer === null;
        v.messages.push(result(`res-${askId}`, ask.call_id, ask.tool, denied ? "Denied by the user" : ask.request.kind === "secret" ? "Wrote the secret to a file of mode 0600" : "ok", undefined, denied));
      }
      emit();
      if (answer !== null) streamTurn(session, ["Thanks. ", "I continue with your answer."]);
    },
    async abortTurn(session) {
      if (streamTimer) clearInterval(streamTimer);
      streamTimer = null;
      endTurn(session);
      emit();
    },
    async setModel(session, model, effort) {
      const v = views.get(session)!;
      v.model = model;
      v.effort = effort ?? null;
      touch(session, { model });
      emit();
    },
    async setMode(session, modes) {
      const v = views.get(session)!;
      v.modes = { ...v.modes, ...modes };
      emit();
    },
    async organizeSession(session, action: OrganizeAction) {
      const t = threadOf(session);
      if (!t) return;
      const inbox = t.inbox;
      const derived = () => (t.status === "waiting" ? "waiting" : t.status === "running" ? "working" : "active");
      switch (action.action) {
        case "pin":
          inbox.pinned = true;
          break;
        case "unpin":
          inbox.pinned = false;
          break;
        case "snooze":
          inbox.snoozed_until = action.until;
          break;
        case "unsnooze":
          inbox.snoozed_until = null;
          break;
        case "settle":
          inbox.settled_at = now();
          inbox.state = "settled";
          break;
        case "archive":
          inbox.archived_at = now();
          inbox.state = "archived";
          break;
        case "reopen":
          inbox.settled_at = null;
          inbox.archived_at = null;
          inbox.state = derived();
          break;
        case "mark_read":
          inbox.unread = false;
          break;
      }
      emit();
    },
    async searchSessions(query) {
      await delay(120);
      const q = query.toLowerCase();
      const hits = [];
      for (const t of state.threads) {
        const text = (views.get(t.session)?.messages ?? [])
          .flatMap((m) => m.content)
          .map((b) => (b.type === "text" ? b.text : ""))
          .join(" ");
        const at = text.toLowerCase().indexOf(q);
        if (q && at >= 0) {
          hits.push({ id: t.session, cwd: state.workspaces.threads[t.session]?.cwd ?? null, model: t.model, mtime: t.active_at, snippet: "…" + text.slice(Math.max(0, at - 30), at + q.length + 50) + "…" });
        }
      }
      return hits;
    },
    async gitDiff(cwd, scope) {
      await delay(150);
      const dirty = Object.values(state.workspaces.threads).some((f) => f.cwd === cwd && f.dirty > 0);
      if (scope === "branch") return gitDiff(dirty || committed.has(cwd) ? BRANCH_DIFF : "");
      return gitDiff(dirty ? WORK_DIFF : "");
    },
    async gitCommit(cwd) {
      await delay(300);
      committed.add(cwd);
      for (const [session, f] of Object.entries(state.workspaces.threads)) if (f.cwd === cwd) state.workspaces.threads[session] = { ...f, dirty: 0 };
      emit();
      return "4be1d07a9c2e";
    },
    async gitPush() {
      await delay(500);
      return "To origin\n   3f2a1c0..4be1d07  wt/turn-checkpoints -> wt/turn-checkpoints";
    },
    async checkpointsList(session) {
      await delay(100);
      const v = views.get(session);
      const prompts = (v?.messages ?? []).filter((m) => m.role === "user").length - (v?.turn ? 1 : 0);
      const t = Date.now();
      return Array.from({ length: Math.max(0, prompts) }, (_, i): Checkpoint => ({
        turn_id: `turn-${i + 1}`,
        ref_name: `refs/helyx/checkpoints/${session}/turn-${i + 1}`,
        sha: (0x9f2c41a + i * 0x1a4d3 + session.length * 0x2b1).toString(16).slice(0, 7).padEnd(7, "0"),
        created_at: t - (prompts - i) * 6 * 60_000,
      })).reverse();
    },
    async checkpointsDiff() {
      await delay(120);
      return { diff: WORK_DIFF, truncated: false };
    },
    async checkpointsRestore() {
      await delay(300);
    },
    async pairCreate(name) {
      await delay(150);
      if (!validPeerName(name)) throw new Error("bad_params: a param is missing, of the wrong type, or unknown");
      return { link: mockPairLink(name), expires_ms: 600_000 };
    },
    async pairList() {
      await delay(100);
      return peers.map((p) => ({ ...p }));
    },
    async pairRevoke(kind, name) {
      await delay(150);
      const i = peers.findIndex((p) => p.kind === kind && p.name === name);
      if (i >= 0) peers.splice(i, 1);
    },
    // The preview server has no product extension: each custom op is unknown.
    async invoke(op) {
      await delay(100);
      throw new InvokeError("unknown_op", `the op ${op} is not known`);
    },
    async invokeOp(op) {
      await delay(100);
      throw new InvokeError("unknown_op", `the op ${op} is not known`);
    },
    async connectPair(text) {
      await delay(200);
      const link = parsePairLink(text);
      if (!link.ok) throw new Error(link.error);
      const { name, address } = link;
      const old = state.paired_servers.find((s) => s.name === name);
      if (old && old.address !== address) throw new Error(`the name ${name} is paired with ${old.address}; make a link with another name`);
      state.paired_servers = [...state.paired_servers.filter((s) => s.name !== name), { name, address }].sort((a, b) => a.name.localeCompare(b.name));
      state.active_server = { kind: "paired", name, address };
      emit();
      return { name, address };
    },
    async selectServer(target) {
      await delay(100);
      if (target.kind === "local") {
        state.active_server = { kind: "local" };
      } else {
        const paired = state.paired_servers.find((s) => s.name === target.name);
        if (!paired) throw new Error(`no paired server is named ${target.name}`);
        state.active_server = { kind: "paired", ...paired };
      }
      emit();
    },
    async removePairedServer(name) {
      await delay(100);
      if (!state.paired_servers.some((s) => s.name === name)) throw new Error(`no paired server is named ${name}`);
      state.paired_servers = state.paired_servers.filter((s) => s.name !== name);
      if (state.active_server.kind === "paired" && state.active_server.name === name) state.active_server = { kind: "local" };
      emit();
    },
    async saveLargePaste(text) {
      await delay(100);
      return `/Users/dev/.helyx/pastes/paste-${Date.now().toString(36)}-${Math.round(text.length / 1024)}k.txt`;
    },
    async openInFinder() {},
    async pickFolder(defaultPath) {
      const picked = window.prompt("Browser Preview Mode: type a folder path", defaultPath ?? ROOT);
      return picked?.trim() || null;
    },
    async addProject(path) {
      const name = path.replace(/\/+$/, "").split("/").pop() || path;
      if (!state.projects.some((p) => p.id === path)) {
        state.projects.push({ id: path, name });
        state.workspaces.projects[path] = { path, git: true };
        emit();
      }
      return { id: path, name };
    },
    async pickFiles() {
      return [`${PROJECTS[0].id}/docs/features/helyx-design-comp.html`];
    },
  };
  return bridge;
}
