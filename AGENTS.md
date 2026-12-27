# AGENTS.md

Instructions for coding agents working in this repository. `CLAUDE.md` symlinks here.

## Project

Helyx is an Elixir framework for stateful, agent-driven desktop and mobile apps. See `README.md` and `docs/architecture.md`.

Key principles:

- **Keep essential complexity, remove accidental complexity.** Prefer small, cohesive modules and standard libraries over custom parsers, extra layers, or speculative abstractions.
- **Core stays small.** Core owns plugin registration, OTP supervision, session/turn/event execution, SQLite persistence, and interface dispatch. Product logic belongs in plugins or apps.
- **Extension surface:** `Helyx.Provider`, `Helyx.Tool`, `Helyx.ModelContext`, `Helyx.Compaction`, and `Helyx.Hook`. Event is data, not an interface.
- **Server owns state; clients stay thin.** One server owns sessions and durable state; desktop (`clients/desktop`) and mobile (`clients/mobile`) share a thin Rust transport tunnel (`clients/rust/`) and TypeScript wire client (`clients/shared/wire/`).
- **Validate at real boundaries, trust inner code.** Validate network input, model tool arguments, external subprocess output, and user config at entry. Do not add defensive layers or tests against in-VM bugs or constructed adversaries — let bugs crash.

## Layout

```text
AGENTS.md          Agent instructions (`CLAUDE.md` symlinks here)
DESIGN.md          Visual tokens for desktop and mobile shells
docs/              Architecture, protocol, and review checklist
lib/helyx/         Core, interfaces, sessions, message shapes
test/              Core tests (mirrors `lib/`)
plugins/bundled/   Bundled plugins (`helyx_plugins`), Hub, WebSocket, `priv/guides/`
cli/               Standalone CLI (`helyx_cli` escript)
apps/<name>/       Products, one Mix project each
clients/rust/      Shared Rust transport tunnel (`core`, `net`, `ffi`)
clients/shared/    Shared TypeScript wire client (`wire/`) and UI helpers
clients/desktop/   Tauri v2 desktop shell
clients/mobile/    Expo / React Native mobile shell
```

## Commands

Run from the repository root:

- `mix test path/to/file_test.exs`: run one test file while iterating (append `:123` for one test)
- `cd plugins/bundled && mix test path/to/file_test.exs`: run one bundled plugin test file
- `mix format`: format Elixir code
- `mix precommit`: scoped, machine-locked local gate for changed Mix projects (skips Dialyzer locally). Pass `--all` or project paths to override scoping.
- `mix precommit.full`: full gate including Dialyzer (slow; only run when asked).
- `cd clients/rust && cargo test`: run Rust tests (`cargo fmt --check`, `cargo clippy --locked --all-targets -- -D warnings`, `cargo test --locked`)

### Verification & testing discipline

GitHub Actions CI (`.github/workflows/ci.yml`) runs all Elixir projects (format, Credo, Dialyzer, `mix test --include integration`, `:cargo`, `mix hex.build`) plus Rust, Desktop, and Mobile.

- **Local loop:** Run only the specific test file(s) you touched while iterating, and run scoped `mix precommit` **at most once** before committing/handing back. Never run `mix precommit.full`, `mix dialyzer`, or untouched project suites locally unless asked.
- **Regression bar:** Each new test must name a concrete regression that no existing test catches. Prefer crisp behavioral tests at real external boundaries over permutation matrices or redundant layer tests.
- **Fold, don't multiply harnesses:** Fold small config/edge checks into existing scenario tests or compact table-driven loops instead of booting fresh `Core`/SQLite/apps per micro-assertion.
- **No internal coupling or constructed adversaries:** Do not inspect `:sys.get_state`, assert exact log/ANSI/error wording, or construct in-VM adversaries.
- **Deletion symmetry:** When simplifying or deleting code, delete superseded tests too.
- **Speed discipline:** Tag external-toolchain tests (`mix compile`, `bwrap`, MCP processes, heavy git repos) with `@tag :integration` and multi-second timer/soak tests with `@tag :slow`.

After changing dependencies in any `mix.exs`, update locks across projects:
`for d in . plugins/* apps/*; do (cd "$d" && mix deps.get); done`

### Test cache (`dejatest`)

[`dejatest`](https://github.com/yakshaverdev/dejatest) skips a test run that already passed on identical code across worktrees (`.dejatest.toml`). If unavailable, run the bare command.

- Prefix local commands in their project dir: `dejatest -- mix test path/to/file_test.exs`, `cd clients/rust && dejatest -- cargo test --locked -p helyx-client-core`.
- Accept `dejatest: cached`; use `dejatest --fresh -- <cmd>` to check flakes.
- Do not wrap `mix precommit`, `--failed`/`--stale`, `--include integration`/`cargo`/`real_claude`, or Vitest in `clients/`.

## Elixir guidelines

- Pattern matching and multiple function clauses over conditional chains.
- `{:ok, result}` / `{:error, reason}` for expected failures; let unexpected bugs crash.
- Structs over bare maps when the shape is known.
- Prefer `GenServer.call/3` over `cast/2` when callers need back-pressure.
- No parentheses on keyword-style macro calls (`field :name, :string`, `plug :foo`).
- Prefer async tests (`use ExUnit.Case, async: true`) testing observable behavior.
- Write concise `@moduledoc` and `@doc` for public modules/functions; `@moduledoc false` for internal modules.
- Prefer `Req` for HTTP; avoid `:httpoison`, `:tesla`, and `:httpc`.
- Split a module only when it owns distinct state or decisions — never purely for line count.

## Module naming

- Core is `Helyx.Core`. Interfaces are `Helyx.<Interface>`.
- Bundled plugins live in `plugins/bundled/lib/helyx/<interface>/` under the `Helyx` root (`Helyx.Provider.OpenAI`, `Helyx.Tool.Bash`).
- Shared helpers between bundled plugins are `@moduledoc false` modules in `plugins/bundled`; one plugin does not depend on another plugin directly.

## Git conventions

- Conventional commits: `type(scope): message`.
- Do not commit generated artifacts (`_build/`, `deps/`, `.elixir_ls/`, `target/`).
- No attribution trailers.
