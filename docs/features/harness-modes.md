# Harness modes and the `/mcp` bridge

Issue #980. Follows ADR 0016 §3 and `docs/research/t3code-harness-adapters.md`.

## Goal

The harness providers (`Helyx.Provider.ClaudeCode`, `Helyx.Provider.Codex`) run their own native tools. This change gives them two things:

1. The Helyx tools of the session, over a standard MCP server, beside their native tools.
2. One set of runtime modes for every harness: how much the harness asks before it acts, and a basic plan mode.

## Modes

A session has two modes. Both go to each `init/3` as Core options, after the options of Core and before `:provider_opts`.

| Option | Values | Default |
|---|---|---|
| `:permission_mode` | `:supervised`, `:auto_accept_edits`, `:auto`, `:full_access` | `:full_access` |
| `:interaction_mode` | `:default`, `:plan` | `:default` |

- `Helyx.Session.start/2` and `Helyx.Session.resume/2` take both options. Another value gives `{:error, :invalid_mode}`.
- `Helyx.Session.set_mode/2` changes one or both for later turns; an absent key keeps its mode. While a turn is running, mode increases never apply until the next turn, while decreases apply immediately to subsequent Helyx tool calls, approvals, and settle checks (and never undo within the same turn). A running native harness process keeps its launch modes until idle — call `Helyx.Session.abort/1` for an immediate stop.
- Model providers (`Helyx.Provider.Loop`) do not enforce `interaction_mode: :plan` on their own; `:plan` is enforced by the harness providers below.
- Persisted sessions store non-secret execution limits (`tools`, `permission_mode`, `interaction_mode`, `max_output_tokens`, `providers`) in `Helyx.Store` (`user_version = 1`). When resuming a stopped session, saved and requested limits combine monotonically so a restart or omitted option never silently broadens a restricted session (temporary `:supervised` resumes from Hub or WebSocket pass `persist_limits: false` so they enforce `:supervised` without permanently downgrading the stored policy). An interactive attach without `require_limits: true` keeps the running session's modes; passing `require_limits: true` (or explicit `limits:` on `prompt/3`, `steer/3`, `follow_up/3`) refuses incompatible live sessions with `{:error, :limits_exceeded}`.
- A fresh subscription reports both modes in its snapshot. The desktop shows the server values and applies its own changes after the server confirms them. An event replay or an older server can omit the modes. The desktop then shows unknown access until it receives a fresh snapshot or confirms a selection.
- A mode change does not reach a running provider process. When the session is idle, it closes a provider process whose modes are not the current modes (`Helyx.Session.Server.TurnLoop`, `close_switched/1`), as it does for a model switch. A running provider process keeps its launch modes until the turn ends (so native harness tools do not see a mid-turn decrease — use `Helyx.Session.abort/1` to stop immediately), while subsequent Helyx tool calls and approvals during the turn see the stricter mode. The next turn starts the program again with the new modes, and both harnesses resume their stored session so the history stays.

### Claude Code

| Permission mode | `--permission-mode` |
|---|---|
| `:supervised` | `manual` |
| `:auto_accept_edits` | `acceptEdits` |
| `:auto` | `auto` |
| `:full_access` | `bypassPermissions` |

- `:plan` gives `--permission-mode=plan`. With `:full_access`, it also gives `--allow-dangerously-skip-permissions`.
- Every mode but `bypassPermissions` adds `--permission-prompt-tool=stdio`. The program then asks the host with a `can_use_tool` control request.
- A `can_use_tool` request of a running turn becomes `{:approval, request_id, tool_use_id}`. The session decides it with its `before_tool` hooks (ADR 0013 §4). With no hook, the session denies it.
- `:allow` answers `{"behavior": "allow", "updatedInput": <input of the request>}`. `{:deny, reason}` answers `{"behavior": "deny", "message": reason}`.
- An allowed `ExitPlanMode` also sets the mode of the permission mode for the rest of the program (`updatedPermissions: [{type: "setMode", ...}]`). This is the approval of the plan.
- A `can_use_tool` request with no running turn is denied at once.
- The modes are not part of the stored id, so a change of mode resumes the same Claude session.

### Codex

| Permission mode | `approvalPolicy` | `sandbox` | `approvalsReviewer` |
|---|---|---|---|
| `:supervised` | `untrusted` | `read-only` | `user` |
| `:auto_accept_edits` | `on-request` | `workspace-write` | `user` |
| `:auto` | `on-request` | `workspace-write` | `auto_review` |
| `:full_access` | `never` | `danger-full-access` | `user` |

- `thread/start` and every `thread/resume` send all three values, because a resume does not keep them (`docs/research/codex-app-server.md`).
- The provider options `codex_sandbox` and `codex_approval_policy` can narrow the value of the mode, never broaden it (`docs/features/long-lived-harness.md`).
- `:plan` sets `capabilities.experimentalApi` on `initialize` and sends `collaborationMode: {mode: "plan", settings: {model}}` on each `turn/start`. Not verified: whether a thread keeps the plan mode after a resume with no `collaborationMode`.

### Settle before an interrupt and a close

Each harness settles every open approval request before it sends an interrupt and before it closes the program:

- Claude Code denies each open `can_use_tool` request.
- Codex answers each open approval request with `{"decision": "cancel"}`.

A later answer of the session for a settled request writes nothing.

## The `/mcp` bridge

`Helyx.MCPServer` serves `POST /mcp` on the loopback listener of `Helyx.Transport.WebSocket`. The public listener answers 404 on that path.

- **Protocol.** Streamable HTTP, with JSON answers only (no SSE stream). Methods: `initialize`, `ping`, `tools/list`, `tools/call`. A notification gets 202. Another method gets the JSON-RPC error -32601. Another HTTP method gets 405. The body is at most 1 MiB (413).
- **Grants.** At `init/3`, a harness provider asks `Helyx.MCPServer.grant/2` for a grant with the tool specs of the session. `MCPServer` omits bundled coding/loop tools that duplicate harness-native tools (`Helyx.Tool.Read`, `Write`, `Edit`, `Bash`, `Grep`, `Find`, `WebFetch`, `Skill`, `Todo`, `ToolSearch`) when those bundled modules are registered on `core`, keeping additive Helyx tools (`agent`, `question`, `product`, `session_*`, `schedule*`, `preview_*`, etc.) and any custom product tools (even if a custom tool reuses one of those names). When no tools remain after filtering, `grant/2` returns `:none` and no `/mcp` server is attached to the harness. Otherwise the grant is a random token of 32 bytes. The server keeps only its SHA-256, with the pid of the provider process, and drops it when that process ends. A request with no `Authorization: Bearer <token>`, or with a token of no grant, gets 401. With no transport for the Core, there is no grant and no MCP config.
- **The program gets the server beside its native tools.** The token goes in the environment variable `HELYX_MCP_TOKEN` of the program, not in its arguments.
  - Claude Code: `--mcp-config={"mcpServers":{"helyx":{"type":"http","url":...,"headers":{"Authorization":"Bearer ${HELYX_MCP_TOKEN}"}}}}`.
  - Codex: `-c mcp_servers.helyx.url="..."` and `-c mcp_servers.helyx.bearer_token_env_var=HELYX_MCP_TOKEN`.
- **A call runs as a Helyx tool request.** `tools/call` sends `{:mcp_call, caller, ref, name, arguments}` to the provider process. With a running turn, the provider gives the event `{:tool_request, call_id, name, arguments}`, so the session runs the tool with its hooks, its bounds, and its aborts (`docs/features/one-provider-path.md`, "Helyx tools inside the program"). The result of the session goes back to the waiting HTTP request. With no running turn, the call gets an error result at once. If the provider process ends, the call gets an error result.
- **Several transports.** The first transport of a Core holds the grants and gives their URL. Each transport serves `/mcp` from them.

## Wire

Protocol 17 (ADR 0008):

- `start` takes `permission_mode?` and `interaction_mode?`.
- `set_mode` `{session, permission_mode?, interaction_mode?}` answers `{}`. Under a Hub it is a write operation of the owner.
- `clients/rust/core` has `Operation::set_mode`.

## Out of scope

- Deferred `tool_search` discovery over `/mcp`: `tools/list` lists the filtered tools granted to the provider.
- Codex `item/permissions/requestApproval`, `item/tool/requestUserInput`, and `mcpServer/elicitation/request`.
- `acceptForSession` answers.
