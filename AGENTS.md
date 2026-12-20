# AGENTS.md

Instructions for coding agents working in this repository. `CLAUDE.md` symlinks here.

## Project

Helyx is a BEAM-native substrate for malleable software: an Elixir framework for agent-native, stateful products (coding control planes like T3 Code, personal gateways like OpenClaw, and domain apps whose embedded agent modifies their own data, automations, and native UIs). Read `README.md` for the architecture.

Key design principles:

- **Keep essential complexity, remove accidental complexity.** Prefer small, cohesive modules and standard libraries over hand-rolled parsers, custom protocols, or speculative abstractions.
- **Core stays small.** Core contains plugin registration, OTP supervision, clean session/turn/event execution, and interface dispatch. Product-specific logic belongs in plugins or apps.
- **Extension surface:** `Helyx.Provider`, `Helyx.Tool`, `Helyx.ModelContext`, `Helyx.Compaction`, `Helyx.Memory`, and `Helyx.Hook`. Event is data, not an interface.
- **Server owns state; native clients stay thin.** One server owns sessions and durable state; desktop (Tauri v2 in `clients/desktop`) and mobile (Expo/React Native in `clients/mobile`) clients share `clients/rust/core` + `net` (+ `ffi` on mobile) over the WebSocket wire (ADR 0017, ADR 0018).
- **Validate at real boundaries, trust inner code.** Validate network input, model tool arguments, external subprocess output, and user config at entry. Do not add defensive layers or tests against in-VM bugs or constructed adversaries — let bugs crash.

## Repository layout

```text
AGENTS.md          Agent instructions (this file). CLAUDE.md symlinks here.
CONTEXT.md         Domain glossary
docs/
  adr/             Architecture decision records: NNNN-<slug>.md
  agents/          Review checklist and tracker conventions
  features/        Feature design docs
  research/        External source research
lib/helyx/         Helyx core, interfaces, session, and message shapes
test/              Core tests (mirrors lib/)
plugins/bundled/   Bundled plugins (`helyx_plugins`, path dep on root)
plugins/tui/       Optional TUI client (`helyx_tui`, depends on `ex_ratatui`)
apps/<name>/       Products, one Mix project each
clients/rust/      Shared Rust client kit (`core`, `net`, `ffi`)
clients/desktop/   Tauri v2 desktop app (`src/` React/TS UI, `src-tauri/` Rust bridge)
clients/mobile/    Expo/React Native iOS + Android app (`modules/helyx-ffi/` wraps `clients/rust/ffi`)
```

## Commands

Run from the repository root:

- `mix test`: run root project tests
- `mix test path/to/file_test.exs:123`: run one test by line
- `mix format`: format Elixir code
- `mix precommit`: runs `deps.get --check-locked`, `format`, `compile --warnings-as-errors`, `dialyzer`, `test`, and `credo --strict` across root, `plugins/*`, and `apps/*`. Set `HELYX_SLOW=1` to include `:slow` tests.
- `cd plugins/bundled && mix test <file>`: run one bundled plugin test file
- `cd clients/rust && cargo test`: run Rust client kit tests (use `cargo fmt --check`, `cargo clippy --locked --all-targets -- -D warnings`, `cargo test --locked`)

CI (`.github/workflows/ci.yml`) runs the `mix precommit` steps per project with `format --check-formatted`, `mix hex.build` for the three packages, and the Rust kit, Desktop, and Mobile checks.

After changing dependencies in any `mix.exs`, update locks across projects:
`for d in . plugins/* apps/*; do (cd "$d" && mix deps.get); done`

## Elixir guidelines

- Pattern matching and multiple function clauses over conditional chains.
- `{:ok, result}` / `{:error, reason}` for expected failures; let unexpected bugs crash.
- Structs over bare maps when the shape is known.
- Prefer `GenServer.call/3` over `cast/2` when callers need back-pressure.
- Do not add parentheses to keyword-style macro calls (`field :name, :string`, `plug :foo`).
- Prefer async tests (`use ExUnit.Case, async: true`) testing observable behavior, not `:sys.get_state` internals or tight wall-clock upper bounds.
- Write `@moduledoc` and `@doc` for public modules/functions; `@moduledoc false` for internal modules.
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
