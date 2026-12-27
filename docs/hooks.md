# Helyx Hooks

`Helyx.Hook` (`lib/helyx/interfaces/hook.ex`) intercepts tool execution and turn settlement. Every hook plugin must implement at least one hook point and `limit/1` (or `limit/2`) returning a timeout in ms (`1..600_000`).

## Hook points

- **`before_tool(call)`** → `:allow | {:allow, text} | :pass | {:deny, text}`
  Runs in plugin order before each tool call. A `:deny`, exception, timeout, or invalid return stops the chain and denies the call (fail-closed). Observer-only hooks return `:pass` so they neither write an audit entry nor approve provider-owned tool calls (which require at least one explicit `:allow`).
- **`after_tool(event)`** → `:keep | {:replace, {:ok | :error, text}}`
  Runs after each tool call. A failure keeps the previous result and emits a `:notice`.
- **`before_settle(settle)`** → `:settle | {:continue, text}`
  Runs after a turn ends normally, before queued messages are processed. Returning `{:continue, text}` starts a follow-up turn (capped at 8 consecutive continues).

Hooks run inside isolated tasks. Tool hooks (`before_tool` / `after_tool`) can prompt clients interactively via `Helyx.Hook.ask/1`; `before_settle` hooks cannot (`{:error, :not_running}`).

## Bundled hooks

- **`Helyx.Hook.Approval`** (`plugins/bundled/lib/helyx/hook/approval.ex`) — rule-based tool approval gate (`rules`, `default`, `limit_ms`).
- **`Helyx.Hook.PathBoundary`** (`plugins/bundled/lib/helyx/hook/path_boundary.ex`) — per-session write containment (`root: :cwd | path`, `outside: :ask | :deny | :allow`, `allow_paths`, `exempt_tools`, `path_keys`), resolving `..` and symlinks via `Helyx.ProtectedPath.realpath/1`. Shell `bash` commands are optionally wrapped by `Helyx.Sandbox` (default `:auto` falls back to unsandboxed execution when no OS sandbox is available; set `:required` to fail closed).
