// Browser Preview Mode: an in-memory Helyx server with realistic threads, so
// the whole UI runs and can be checked in any browser without Tauri.

import type { Bridge } from "./bridge";
import type {
  Ask,
  Checkpoint,
  DesktopState,
  Inbox,
  Message,
  OrganizeAction,
  SessionView,
  Thread,
  UiBlock,
} from "./types";

const now = () => Math.floor(Date.now() / 1000);
const delay = (ms: number) => new Promise((r) => setTimeout(r, ms));

const UNCOMMITTED_DIFF = `diff --git a/lib/helyx/auth/token.ex b/lib/helyx/auth/token.ex
index 3f2a1c0..8b9d4e2 100644
--- a/lib/helyx/auth/token.ex
+++ b/lib/helyx/auth/token.ex
@@ -14,12 +14,19 @@ defmodule Helyx.Auth.Token do
   @refresh_margin_s 60

-  def refresh(%__MODULE__{} = token) do
-    if expired?(token), do: fetch_new(token), else: {:ok, token}
+  @doc "Refreshes the token once, even when many callers ask at the same time."
+  def refresh(%__MODULE__{} = token) do
+    :global.trans({__MODULE__, token.subject}, fn ->
+      case expired?(token) do
+        true -> fetch_new(token)
+        false -> {:ok, token}
+      end
+    end)
   end

   defp expired?(%__MODULE__{expires_at: at}) do
-    DateTime.compare(at, DateTime.utc_now()) == :lt
+    margin = DateTime.add(DateTime.utc_now(), @refresh_margin_s)
+    DateTime.compare(at, margin) == :lt
   end
 end
diff --git a/test/helyx/auth/token_test.exs b/test/helyx/auth/token_test.exs
new file mode 100644
index 0000000..a1b2c3d
--- /dev/null
+++ b/test/helyx/auth/token_test.exs
@@ -0,0 +1,14 @@
+defmodule Helyx.Auth.TokenTest do
+  use ExUnit.Case, async: true
+
+  alias Helyx.Auth.Token
+
+  test "concurrent refreshes fetch one new token" do
+    token = Token.new(subject: "u1", expires_at: ~U[2020-01-01 00:00:00Z])
+
+    results = Task.async_stream(1..20, fn _ -> Token.refresh(token) end) |> Enum.to_list()
+
+    assert length(Enum.uniq(results)) == 1
+  end
+end
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- a/README.md
+++ b/README.md
@@ -40,7 +40,7 @@ Helyx is a BEAM-native substrate for malleable software.

 ## Auth

-Tokens refresh on expiry.
+Tokens refresh 60 seconds before expiry, once per subject.

 ## Sessions

`;

const BRANCH_DIFF =
  UNCOMMITTED_DIFF +
  `diff --git a/lib/helyx/auth/session.ex b/lib/helyx/auth/session.ex
index 4444444..5555555 100644
--- a/lib/helyx/auth/session.ex
+++ b/lib/helyx/auth/session.ex
@@ -8,6 +8,8 @@ defmodule Helyx.Auth.Session do
   def start(user) do
     token = Token.issue(user)
+    # The session keeps the token; refresh reads it under a lock.
+    :ok = Registry.register(user.id, token)
     {:ok, %__MODULE__{user: user, token: token}}
   end
`;

const CHECKPOINT_DIFF = `diff --git a/lib/helyx/auth/token.ex b/lib/helyx/auth/token.ex
index 3f2a1c0..8b9d4e2 100644
--- a/lib/helyx/auth/token.ex
+++ b/lib/helyx/auth/token.ex
@@ -16,4 +16,9 @@ defmodule Helyx.Auth.Token do
-    if expired?(token), do: fetch_new(token), else: {:ok, token}
+    :global.trans({__MODULE__, token.subject}, fn ->
+      case expired?(token) do
+        true -> fetch_new(token)
+        false -> {:ok, token}
+      end
+    end)
`;

function thread(partial: Omit<Partial<Thread>, "inbox"> & Pick<Thread, "session" | "title" | "cwd"> & { inbox?: Partial<Inbox> }): Thread {
  const { inbox, ...rest } = partial;
  return {
    project: partial.cwd,
    branch: "main",
    worktree: false,
    model: "claude-code/sonnet",
    status: "idle",
    active_at: now() - 600,
    dirty: 0,
    ...rest,
    inbox: {
      pinned: false,
      snoozed_until: null,
      settled_at: null,
      archived_at: null,
      state: "active",
      unread: false,
      ...inbox,
    },
  };
}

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

function view(session: string, messages: Message[], extra: Partial<SessionView> = {}): SessionView {
  return {
    session,
    messages,
    turn: null,
    asks: [],
    queue: { steers: 0, follow_ups: 0 },
    model: "claude-code/sonnet",
    permission_mode: "auto_accept_edits",
    interaction_mode: "default",
    usage: { context_tokens: 41_200, context_window: 200_000 },
    ...extra,
  };
}

const TOKEN_DIFF_BLOCK: UiBlock = {
  kind: "diff",
  text: "diff: lib/helyx/auth/token.ex",
  path: "lib/helyx/auth/token.ex",
  added: 8,
  removed: 2,
  hunks: [
    {
      header: "@@ -16,4 +16,10 @@",
      old_start: 16,
      new_start: 16,
      lines: [
        { kind: "context", text: "  def refresh(%__MODULE__{} = token) do", old: 16, new: 16 },
        { kind: "removed", text: "    if expired?(token), do: fetch_new(token), else: {:ok, token}", old: 17, new: null },
        { kind: "added", text: "    :global.trans({__MODULE__, token.subject}, fn ->", old: null, new: 17 },
        { kind: "added", text: "      case expired?(token) do", old: null, new: 18 },
        { kind: "added", text: "        true -> fetch_new(token)", old: null, new: 19 },
        { kind: "added", text: "        false -> {:ok, token}", old: null, new: 20 },
        { kind: "added", text: "      end", old: null, new: 21 },
        { kind: "added", text: "    end)", old: null, new: 22 },
        { kind: "context", text: "  end", old: 18, new: 23 },
      ],
    },
  ],
};

function seed(): { threads: Thread[]; views: Map<string, SessionView> } {
  const t = now();
  const threads: Thread[] = [
    thread({
      session: "s-auth",
      title: "Fix auth token refresh race",
      cwd: "/Users/dev/code/helyx-v3",
      branch: "helyx/auth-race",
      worktree: true,
      status: "waiting",
      active_at: t - 40,
      dirty: 3,
      inbox: { state: "waiting", unread: true },
    }),
    thread({
      session: "s-release",
      title: "Release checklist v0.9",
      cwd: "/Users/dev/code/helyx-v3",
      status: "waiting",
      active_at: t - 300,
      inbox: { pinned: true, state: "waiting" },
    }),
    thread({
      session: "s-ux",
      title: "Redesign Helyx Code UX",
      cwd: "/Users/dev/code/helyx-v3",
      branch: "t3/helyx-code-desktop",
      status: "running",
      active_at: t - 5,
      dirty: 12,
      inbox: { state: "working" },
    }),
    thread({
      session: "s-db",
      title: "Pick a store for usage metrics",
      cwd: "/Users/dev/code/api-server",
      model: "codex/gpt-5.5-codex",
      status: "waiting",
      active_at: t - 900,
      inbox: { state: "waiting" },
    }),
    thread({
      session: "s-ckpt",
      title: "Wire checkpoints into the drawer",
      cwd: "/Users/dev/code/helyx-v3",
      active_at: t - 3_600,
      inbox: { unread: true },
    }),
    thread({
      session: "s-oauth",
      title: "OAuth callback handler",
      cwd: "/Users/dev/code/api-server",
      branch: "helyx/oauth-callback",
      worktree: true,
      model: "codex/gpt-5.5-codex",
      active_at: t - 7_200,
      dirty: 2,
    }),
    thread({
      session: "s-pin",
      title: "Pinned: design tokens audit",
      cwd: "/Users/dev/code/helyx-v3",
      active_at: t - 86_400,
      inbox: { pinned: true },
    }),
    thread({
      session: "s-old1",
      title: "Bump Req to 0.5",
      cwd: "/Users/dev/code/api-server",
      active_at: t - 3 * 86_400,
      inbox: { state: "settled", settled_at: t - 3 * 86_400 },
    }),
    thread({
      session: "s-old2",
      title: "Flaky websocket reconnect test",
      cwd: "/Users/dev/code/helyx-v3",
      active_at: t - 5 * 86_400,
      inbox: { state: "settled", settled_at: t - 5 * 86_400 },
    }),
  ];

  const views = new Map<string, SessionView>();

  const authAsk: Ask = {
    ask_id: "ask-1",
    call_id: "c-auth-3",
    tool: "bash",
    request: {
      kind: "approval",
      text: "Run mix test test/helyx/auth",
      tool: "bash",
      provider: null,
      arguments: JSON.stringify({ command: "mix test test/helyx/auth --trace", timeout: 120 }, null, 2),
    },
  };
  views.set(
    "s-auth",
    view(
      "s-auth",
      [
        user("a1", "Two requests that refresh the same expired token at once both call the provider. Make refresh single-flight and add a test."),
        {
          id: "a2",
          role: "assistant",
          content: [
            { type: "thinking", thinking: "The race is in `Token.refresh/1`: both callers see `expired?` true. A per-subject lock with `:global.trans` keeps it simple and works across nodes." },
            { type: "text", text: "I'll look at the token module and its callers first." },
            { type: "tool_call", id: "c-auth-1", name: "read", arguments: { path: "lib/helyx/auth/token.ex" } },
            { type: "tool_call", id: "c-auth-2", name: "grep", arguments: { pattern: "Token.refresh", path: "lib/" } },
          ],
        },
        result("a3", "c-auth-1", "read", "defmodule Helyx.Auth.Token do\n  ...\nend"),
        result("a4", "c-auth-2", "grep", "lib/helyx/auth/session.ex:21\nlib/helyx/auth/plug.ex:44"),
        assistant("a5", "", [{ id: "c-auth-4", name: "edit", args: { path: "lib/helyx/auth/token.ex" } }]),
        result("a6", "c-auth-4", "edit", "Edited lib/helyx/auth/token.ex", [TOKEN_DIFF_BLOCK]),
        assistant(
          "a7",
          "The refresh now takes a **per-subject lock**, so only the first caller fetches a new token; the others read it.\n\nI added `test/helyx/auth/token_test.exs` and want to run the auth tests:",
          [{ id: "c-auth-3", name: "bash", args: { command: "mix test test/helyx/auth --trace" } }],
        ),
      ],
      { asks: [authAsk] },
    ),
  );

  views.set(
    "s-release",
    view(
      "s-release",
      [
        user("r1", "Run the release checklist for v0.9 and publish the Hex package."),
        {
          id: "r2",
          role: "assistant",
          content: [
            { type: "text", text: "The changelog, version bump, and docs build are done. Publishing needs your Hex API key." },
            { type: "tool_call", id: "c-rel-1", name: "request_secret", arguments: { label: "HEX_API_KEY", delivery: "file" } },
          ],
        },
      ],
      {
        asks: [
          {
            ask_id: "ask-2",
            call_id: "c-rel-1",
            tool: "request_secret",
            request: { kind: "secret", text: "secret: HEX_API_KEY", label: "HEX_API_KEY", hint: "hex.pm → Dashboard → Keys → Generate (api:write)", delivery: "file" },
          },
        ],
      },
    ),
  );

  views.set(
    "s-db",
    view(
      "s-db",
      [user("d1", "We need to store per-request usage metrics. Propose a store and wire it in.")],
      {
        model: "codex/gpt-5.5-codex",
        interaction_mode: "plan",
        asks: [
          {
            ask_id: "ask-3",
            call_id: "c-db-1",
            tool: "question",
            request: {
              kind: "form",
              text: "Two choices before I plan the store",
              questions: [
                {
                  header: "Store",
                  question: "Where should usage metrics live?",
                  multi_select: false,
                  options: [
                    { label: "SQLite (Hub)", description: "Same file as the Hub records; no new service" },
                    { label: "Postgres", description: "The api-server database; needs a migration" },
                    { label: "ClickHouse", description: "Columnar; best for large volumes, a new service" },
                  ],
                },
                {
                  header: "Keep",
                  question: "Which dimensions do you need?",
                  multi_select: true,
                  options: [
                    { label: "Model", description: "Provider and model ref" },
                    { label: "Tokens", description: "Input, output, and cache tokens" },
                    { label: "Cost", description: "Cost in USD at the time of the call" },
                  ],
                },
              ],
            },
          },
        ],
      },
    ),
  );

  views.set(
    "s-ux",
    view(
      "s-ux",
      [
        user("u1", "Build the v1 desktop shell: sidebar inbox, transcript, composer, and the diff drawer."),
        {
          id: "u2",
          role: "assistant",
          content: [
            { type: "thinking", thinking: "Start from the design tokens, then the shell layout, then each surface." },
            { type: "text", text: "## Plan\n\nI'll build the shell in three passes:\n\n1. **Tokens** — dark and light palettes, type scale\n2. **Layout** — titlebar, sidebar, stage, drawer\n3. **Surfaces** — transcript, composer, asks\n\nFirst I read the scope docs." },
            { type: "tool_call", id: "c-ux-1", name: "read", arguments: { path: "docs/features/helyx-code-ux-scope.md" } },
            { type: "tool_call", id: "c-ux-2", name: "read", arguments: { path: "docs/features/helyx-code-design.md" } },
            { type: "tool_call", id: "c-ux-3", name: "bash", arguments: { command: "ls clients/desktop/src" } },
            { type: "tool_call", id: "c-ux-4", name: "write", arguments: { path: "clients/desktop/src/styles/tokens.css" } },
          ],
        },
        result("u3", "c-ux-1", "read", "# Helyx Code — Product UX…"),
        result("u4", "c-ux-2", "read", "# Helyx Code — Desktop UX…"),
        result("u5", "c-ux-3", "bash", "ls: clients/desktop/src: No such file or directory", undefined, true),
        result("u6", "c-ux-4", "write", "Wrote 212 lines", [
          { kind: "plan", text: "plan", steps: [
            { text: "Design tokens (dark + light)", done: true },
            { text: "Shell layout and titlebar", done: true },
            { text: "Transcript and composer", done: false },
            { text: "Diff & Git drawer", done: false },
          ] },
          { kind: "todo", text: "todo", items: [
            { text: "Contrast check every text pair", status: "done" },
            { text: "Keyboard shortcuts table", status: "in_progress" },
            { text: "Browser preview mode", status: "pending" },
          ] },
        ]),
        assistant("u7", "Tokens are in. A quick sketch of the layout:\n\n```text\n┌ titlebar ───────────────────────────┐\n│ sidebar │ transcript      │ drawer  │\n│         │ composer        │         │\n└─────────────────────────────────────┘\n```\n\nNow the shell component:\n\n```tsx\nexport function Shell({ children }: { children: ReactNode }) {\n  return <div className=\"shell\">{children}</div>;\n}\n```\n\nSee [the design doc](https://example.com/design) for the measures."),
      ],
      {
        turn: { id: "turn-ux-2", partial: null, elapsed_ms: 18_000 },
        usage: { context_tokens: 96_400, context_window: 200_000 },
      },
    ),
  );

  views.set(
    "s-ckpt",
    view("s-ckpt", [
      user("k1", "Add the checkpoints timeline to the drawer."),
      assistant("k2", "Done. The drawer lists turn checkpoints newest first; **Restore** asks for confirmation and then resets the work tree.\n\n- `checkpoints_list` feeds the timeline\n- `checkpoints_diff` previews against the work tree\n- `checkpoints_restore` restores files"),
    ]),
  );
  for (const t of threads) if (!views.has(t.session)) views.set(t.session, view(t.session, [user(t.session + "-1", t.title), assistant(t.session + "-2", `Finished: ${t.title}.`)], { model: t.model }));
  return { threads, views };
}

const UX_STREAM = [
  "Writing the shell component now. ",
  "The titlebar keeps a 76px inset for the traffic lights, ",
  "the sidebar is 260px, ",
  "and the drawer overlays the transcript below 1200px.\n\n",
  "Next: the composer with its model, permission, and plan controls.",
];

export function createMockBridge(): Bridge {
  const { threads, views } = seed();
  const state: DesktopState = {
    server: { kind: "starting" },
    providers: [
      { id: "claude-code", harness: true, available: true, models: ["sonnet", "opus", "haiku"] },
      { id: "codex", harness: true, available: true, models: ["gpt-5.5-codex", "gpt-5.5-mini"] },
      { id: "opencode", harness: true, available: false, models: [], setup_command: "curl -fsSL https://opencode.ai/install | bash && opencode auth login" },
      { id: "antigravity", harness: true, available: false, models: [], setup_command: "npm i -g @google/antigravity && antigravity login" },
      { id: "grok", harness: true, available: false, models: [], setup_command: "npm i -g @xai/grok-build && grok login" },
      { id: "fake", harness: false, available: true, models: ["echo"] },
    ],
    threads,
    initial_cwd: "/Users/dev/code/helyx-v3",
    recent_projects: ["/Users/dev/code/helyx-v3", "/Users/dev/code/api-server", "/Users/dev/notes"],
    git_projects: { "/Users/dev/code/helyx-v3": true, "/Users/dev/code/api-server": true, "/Users/dev/notes": false },
    followed: null,
    pairing: {
      link: "helyx://pair?host=192.168.1.20:4317&fp=sha256:9f86d081884c7d65&token=prev-7Q2M",
      pin: "482 913",
      devices: [{ name: "iPhone 17 Pro", paired_at: now() - 12 * 86_400 }],
    },
  };
  const stateListeners = new Set<(s: DesktopState) => void>();
  let followed: string | null = null;
  let streamTimer: ReturnType<typeof setInterval> | null = null;

  const emit = () => {
    state.followed = followed ? views.get(followed) ?? null : null;
    const snapshot = structuredClone(state);
    stateListeners.forEach((l) => l(snapshot));
  };
  const threadOf = (session: string) => state.threads.find((t) => t.session === session);
  const touch = (session: string, patch: Partial<Thread>) => {
    const t = threadOf(session);
    if (t) Object.assign(t, patch, { active_at: now() });
  };

  // The server comes up a moment after launch, like `helyx serve` would.
  setTimeout(() => {
    state.server = { kind: "connected", remote: null };
    emit();
  }, 700);

  function streamTurn(session: string, chunks: string[], then?: () => void) {
    const v = views.get(session)!;
    const turnId = `turn-${Date.now()}`;
    const partial: Message = { id: `${turnId}-m`, role: "assistant", content: [{ type: "text", text: "" }] };
    v.turn = { id: turnId, partial, elapsed_ms: 0 };
    touch(session, { status: "running", inbox: { ...threadOf(session)!.inbox, state: "working" } });
    let i = 0;
    if (streamTimer) clearInterval(streamTimer);
    streamTimer = setInterval(() => {
      if (!v.turn) {
        clearInterval(streamTimer!);
        return;
      }
      v.turn.elapsed_ms += 450;
      if (i < chunks.length) {
        (partial.content[0] as { text: string }).text += chunks[i++];
      } else {
        clearInterval(streamTimer!);
        streamTimer = null;
        v.messages.push(partial);
        v.turn = null;
        const t = threadOf(session)!;
        touch(session, { status: "idle", inbox: { ...t.inbox, state: "active", unread: followed !== session } });
        then?.();
      }
      emit();
    }, 450);
  }

  const bridge: Bridge = {
    preview: true,
    async getSnapshot() {
      state.followed = followed ? views.get(followed) ?? null : null;
      return structuredClone(state);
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
      if (session === "s-ux" && v?.turn && !v.turn.partial) streamTurn(session, UX_STREAM);
      emit();
    },
    async startSession(r) {
      await delay(250);
      const session = `s-${Date.now().toString(36)}`;
      const title = r.prompt.split("\n")[0].slice(0, 60) || "New thread";
      state.threads.push(
        thread({
          session,
          title,
          cwd: r.cwd,
          branch: r.worktree ? `helyx/${r.worktree.branch}` : state.git_projects[r.cwd] ? "main" : null,
          worktree: !!r.worktree,
          model: r.model,
          active_at: now(),
        }),
      );
      views.set(session, view(session, [user(`${session}-u`, r.prompt)], { model: r.model, permission_mode: r.permissionMode, interaction_mode: r.interactionMode }));
      followed = session;
      emit();
      streamTurn(session, [
        "Sure. ",
        "Here is how I would start:\n\n",
        "1. Read the relevant modules\n",
        "2. Write a failing test\n",
        "3. Make the change and run the suite\n\n",
        "I am in **preview mode**, so this reply is canned.",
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
        return { kind: "aside", answer: `Short answer, from the fast utility model: **${text.slice(0, 80)}** — the main turn keeps running; nothing here enters its context.` };
      }
      if (delivery === "handoff") {
        const t = threadOf(session);
        return {
          kind: "handoff",
          source_session: session,
          prompt: `Continue "${t?.title ?? session}" in a fresh thread.\n\n## Goal\n${text || "Finish the remaining work."}\n\n## Where we are\n- The token refresh takes a per-subject lock\n- A concurrency test covers it\n\n## Next\n- Run the auth suite\n- Commit and open a PR`,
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
      streamTurn(session, ["Got it. ", "Working on: ", text.slice(0, 120), "\n\nThis is a canned reply of **Browser Preview Mode**."]);
      return { kind: "queued" };
    },
    async answerAsk(session, askId, answer) {
      const v = views.get(session)!;
      const ask = v.asks.find((a) => a.ask_id === askId);
      v.asks = v.asks.filter((a) => a.ask_id !== askId);
      const t = threadOf(session)!;
      touch(session, { status: "idle", inbox: { ...t.inbox, state: "active" } });
      if (ask) {
        const denied = answer === null;
        v.messages.push(
          result(`res-${askId}`, ask.call_id, ask.tool, denied ? "Denied by the user" : ask.request.kind === "secret" ? "Wrote the secret to /tmp/helyx-secret-8f2a (0600)" : "ok", undefined, denied),
        );
      }
      emit();
      if (answer !== null) streamTurn(session, ["Thanks. ", "Continuing with your answer."]);
    },
    async abortTurn(session) {
      const v = views.get(session)!;
      if (streamTimer) clearInterval(streamTimer);
      streamTimer = null;
      if (v.turn?.partial) v.messages.push(v.turn.partial);
      v.turn = null;
      v.queue = { steers: 0, follow_ups: 0 };
      touch(session, { status: "idle", inbox: { ...threadOf(session)!.inbox, state: "active" } });
      emit();
    },
    async setModel(session, model) {
      views.get(session)!.model = model;
      touch(session, { model });
      emit();
    },
    async setMode(session, mode) {
      const v = views.get(session)!;
      if (mode.permissionMode) v.permission_mode = mode.permissionMode;
      if (mode.interactionMode) v.interaction_mode = mode.interactionMode;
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
          hits.push({ id: t.session, cwd: t.cwd, model: t.model, mtime: t.active_at, snippet: "…" + text.slice(Math.max(0, at - 30), at + q.length + 50) + "…" });
        }
      }
      return hits;
    },
    async gitDiff(_cwd, scope) {
      await delay(150);
      return {
        diff: scope === "branch" ? BRANCH_DIFF : UNCOMMITTED_DIFF,
        truncated: false,
        files: [
          { path: "lib/helyx/auth/token.ex", status: "modified", added: 9, removed: 2 },
          { path: "test/helyx/auth/token_test.exs", status: "untracked", added: null, removed: null },
          { path: "README.md", status: "modified", added: 1, removed: 1 },
          ...(scope === "branch" ? [{ path: "lib/helyx/auth/session.ex", status: "modified" as const, added: 2, removed: 0 }] : []),
        ],
      };
    },
    async gitCommit() {
      await delay(300);
      return "8b9d4e2";
    },
    async gitPush() {
      await delay(500);
      return "To github.com:helyx/helyx.git\n   3f2a1c0..8b9d4e2  helyx/auth-race -> helyx/auth-race";
    },
    async checkpointsList(session) {
      await delay(100);
      const t = Date.now();
      const v = views.get(session);
      const prompts = (v?.messages ?? []).filter((m) => m.role === "user").map((m) => (m.content[0] as { text: string }).text);
      const labels = prompts.length ? prompts : ["Initial prompt"];
      return labels
        .map((label, i): Checkpoint => ({
          turn_id: `turn-${i + 1}`,
          ref_name: `refs/helyx/checkpoints/${session}/turn-${i + 1}`,
          sha: (0x3f2a1c0 + i * 0x1111).toString(16).slice(0, 7),
          created_at: t - (labels.length - i) * 6 * 60_000,
          label,
        }))
        .reverse();
    },
    async checkpointsDiff() {
      await delay(120);
      return { diff: CHECKPOINT_DIFF, truncated: false };
    },
    async checkpointsRestore() {
      await delay(300);
    },
    async saveLargePaste(text) {
      await delay(100);
      return `/Users/dev/.helyx/pastes/paste-${Date.now().toString(36)}-${Math.round(text.length / 1024)}k.txt`;
    },
    async openInFinder() {},
    async pickFolder(defaultPath) {
      const picked = window.prompt("Browser Preview Mode: type a folder path", defaultPath ?? "/Users/dev/code");
      return picked?.trim() || null;
    },
    async pickFiles() {
      return ["/Users/dev/code/helyx-v3/docs/features/helyx-code-ux-scope.md"];
    },
  };
  return bridge;
}
