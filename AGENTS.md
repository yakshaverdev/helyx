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

- `mix test path/to/file_test.exs`: run one test file while iterating (fast inner loop; append `:123` for one test)
- `cd plugins/bundled && mix test path/to/file_test.exs`: run one bundled plugin test file
- `mix format`: format Elixir code
- `mix precommit`: **scoped, machine-locked local gate.** Detects changed Mix projects relative to `origin/master`, restores/publishes the local deps cache, runs `deps.get --check-locked`, `format`, `compile --warnings-as-errors`, scoped `credo --strict`, and sequential `mix test` only for affected projects (compile-checking downstream dependents). **Skips Dialyzer locally.** Pass `--all` or project paths (e.g., `mix precommit plugins/bundled`) to override scoping.
- `mix precommit.full`: full 4-project gate including Dialyzer (slow; only run when explicitly asked).
- `mix helyx.audit`: pre-release Hex advisory/retirement audit across every shipped Mix project (root, `plugins/*`, `apps/*`) against locked versions without modifying files. Requires Hex `>= 2.8.0`, fetched locked deps (`mix deps.get --check-locked` per project), and network access; routine local tests stay offline (`docs/features/local-release.md`).
- `cd clients/rust && cargo test`: run Rust client kit tests (use `cargo fmt --check`, `cargo clippy --locked --all-targets -- -D warnings`, `cargo test --locked`)

### Verification & testing discipline (overrides global TDD / "test every property" rules)

GitHub Actions CI (`.github/workflows/ci.yml`) runs all 7 required jobs — all 4 Elixir projects (with `format --check-formatted`, `credo --strict`, Dialyzer, `mix test --include integration`, `:cargo`, `mix hex.build`) plus Rust, Desktop, and Mobile — in **~2m40s total** on isolated runners. Running the full matrix or Dialyzer locally across fresh worktrees burns 7–9 minutes, oversubscribes the host, and adds almost no safety over CI.

- **Local loop:** Run only the specific test file(s) you touched while iterating, and run scoped `mix precommit` **at most once** before committing/handing back. Never run `mix precommit.full`, `mix dialyzer`, or untouched project test suites locally unless the user explicitly asks.
- **Regression bar (overrides any global `first-draft` or TDD "test every property" skill in this repo):** Each new test must name a concrete regression that no existing test catches. Prefer crisp behavioral tests at real external boundaries over permutation matrices or redundant layer tests.
- **Fold, don't multiply harnesses:** Fold small config, flag, and edge checks into existing lifecycle/scenario tests or compact table-driven loops instead of spinning up a fresh `Core`/SQLite/scaffolded app or helper GenServer per micro-assertion. Keep test LOC lean.
- **No internal coupling or constructed adversaries:** Do not write tests that inspect `:sys.get_state`, assert exact log/ANSI/error wording, or construct in-VM adversaries (broken exception modules, 400k-digit bignums, wrong struct types from in-VM providers).
- **Deletion symmetry:** When simplifying or deleting code, delete superseded and redundant tests too; shrinking test count is encouraged.
- **Speed discipline:** Default `mix test` is the fast local tier. Tag tests that spawn real external toolchains (`mix compile`, `bwrap`, MCP processes, heavy multi-commit git repos) with `@tag :integration` (excluded locally, always run on PR CI) and multi-second timer/soak tests with `@tag :slow` (nightly `.github/workflows/slow.yml`).

After changing dependencies in any `mix.exs`, update locks across projects:
`for d in . plugins/* apps/*; do (cd "$d" && mix deps.get); done`

### Test cache (dejatest)

[`dejatest`](https://github.com/yakshaverdev/dejatest) skips a test run that already passed on identical code. All worktrees of a clone share the cache. The config is `.dejatest.toml`. If `dejatest` is not installed, run the bare command.

- Put `dejatest --` before a local test command, in the folder of the project: `dejatest -- mix test path/to/file_test.exs`, `cd clients/rust && dejatest -- cargo test --locked -p helyx-client-core`.
- `dejatest: cached` means that the tests passed on this exact tree. Accept it as the result. To look for a flaky test, use `dejatest --fresh -- <cmd>`.
- Do not wrap `mix precommit` or `.claude/skills/ship/precommit.sh`: they call `dejatest` for the steps that it can cache.
- Do not wrap `mix test --failed` or `--stale` (stored state), `--include integration`, `--include cargo` or `--include real_claude` (external programs), or Vitest in `clients/` (`node_modules` is not in the cache key).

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
