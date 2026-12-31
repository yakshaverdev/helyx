# Live Reload, Boundaries, and Safe-Mode Recovery

## 1. The `product` tool lifecycle

- `product(action: "status")` — returns `mode` (`"full"` or `"safe"`), `running`, `reloading`, active `plugins`, `wire_extensions`, supervised `children`, `source_dir`, `can_reload`, `guide_topics`, `api_modules`, `versions`, and `last_error`.
- `product(action: "reload")` — runs an incremental `mix compile` asynchronously in a staging build directory **before** touching the running app (`status` stays responsive while compiling; concurrent reloads return `reload_in_progress`). If compilation fails, the live app keeps running untouched.
- `product(action: "enter_safe_mode")` — cancels any in-flight compile, stops product children, disables product plugins and wire extensions, and persists safe mode across restarts while keeping the bare server and chat online.
- `product(action: "restart_full")` — restarts product children and re-enables product plugins and wire extensions without recompiling.

Every boot, reload, and mode transition bumps the `"helyx.product"` revision in `Helyx.Changes` so clients waiting on `changes.wait` refresh immediately.

## 2. What `reload` can and cannot do

- **Can reload live:** Elixir modules under your product's namespace (`<Product>.*`), adding/updating/removing `plugins/0`, `children/1` (or `children/0`), and `wire_extensions/0`, plus Desktop UI bundles under `clients/desktop/` (`scope: "all"` or `scope: "ui"` — UI-only reloads keep Elixir children running untouched).
- **Requires a full restart:** Changes to `mix.exs` or `mix.lock` (`deps_changed` error).
- **Requires client rebuild:** Changes under `clients/mobile/`.
- **Namespace guard:** Modules under `Helyx.*` or outside the product namespace are always refused.
- **Non-destructive soft purge:** Reload never hard-kills active sessions. If an in-flight turn is still executing an old module version, `reload` returns a retryable `busy` error — retry after the turn finishes.
- **Harness providers (Claude Code / Codex):** Newly added product tools appear on the next turn after the provider picks up the updated tool list.
- **Releases (`MIX_ENV=prod`):** Reload requires a writable `source_dir` (`HELYX_SOURCE_DIR`) and `mix` on `PATH`; packaged releases without a checkout report `can_reload: false`.

## 3. Safe mode & recovery

- If a product child crash-loops or a product plugin callback fails, `Helyx.ProductSupervisor` automatically stops product children, disables product plugins, records the sanitized error, and enters `:safe` mode while keeping chat active.
- Read `last_error` (shown in `status` and injected automatically in safe mode), fix the failing product file, and call `product(action: "reload")` to restore `:full` mode.
- **Manual safe mode:** When `last_error` is `"manual"` (user requested safe mode explicitly), do **not** call `restart_full` or `reload` unless the user explicitly asks to exit safe mode.

## 4. Path boundaries (`Helyx.Hook.PathBoundary`)

- Generated products enable `Helyx.Hook.PathBoundary` by default.
- Edits outside the configured root prompt for approval (`outside: :ask`) or are refused unconditionally when `HELYX_SOURCE_DIR` locks the server (`outside: :deny`).
- Keep edits strictly inside `source_dir`. Never attempt to edit files under `deps/` or framework internals.
