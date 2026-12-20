# Usage ledger

## Goal

The user runs `mix helyx.stats` in `apps/coding_agent`, or `mix helyx.stats --days 7 --json`, and sees what the saved sessions used in a window: the tokens in, the tokens out, the cache share, and the cost with the marks of the footer; the same values by UTC day, by model, and by project folder; the ten sessions with the highest known cost; the assistant replies by stop reason and model; each tool with its calls, errors, error percentage, and the wall times from a call to its result at p50, p95, and the maximum; the hook answers by point and answer and the denies by tool; the count of compactions; and what the report skipped.

**Derive, not store.** The report folds saved sessions directly from `<sessions_dir>/helyx.db` via `Helyx.Store.with_db/2` in read-only SQLite WAL mode. Nothing new is written, so no cache or secondary table can disagree with the store. The fold lives in `apps/coding_agent` (`CodingAgent.Ledger`) and the Mix task is a thin caller.

The user story: I have run long sessions for a few weeks. I ask which model and which project cost the most, which tools fail, and how long a tool call waits. The report answers directly from the unified SQLite store, concurrently with a running server, and reports any skipped entries instead of guessing.

## Interface changes

### `CodingAgent.Ledger` (`apps/coding_agent/lib/coding_agent/ledger.ex`)

`CodingAgent.Ledger.read(dir, opts) :: {:ok, t()} | {:error, :invalid_window | :invalid_cwd}` opens `<dir>/helyx.db` via `Helyx.Store.with_db/2` and folds stored sessions and `session_entries` over the window into a ledger.

| Option | Meaning |
| ------ | ------- |
| `:since` | the start of the window, a UTC `DateTime`, inclusive; required |
| `:until` | the end of the window, a UTC `DateTime`, exclusive; required, and after `:since` |
| `:cwd` | an absolute folder path that keeps one project after `Path.expand/1` of it and of each session `cwd`; absent for every folder; a relative path is `:invalid_cwd` |
| `:max_files` | lowers the session count limit for a test (default `@max_files`, 10,000) |

The struct holds the window, session counts (`files`, `skipped_files`), entry skip counters (`skipped_entries`, `too_large`, `torn`), `totals`, `by_day`, `by_model`, `by_project`, `sessions`, `replies`, `tools`, `hooks`, `denies`, and `compactions`. `sessions` holds one entry per folded session keyed by session id, with `cwd`, `prompt`, `totals`, and `parent` session id. `tools` holds the calls, errors, a fixed wall-time histogram (`@max_bucket = 40`), and the exact maximum. Every token and cost sum goes through `Helyx.Session.Totals.add/2`; there is no second sum rule.

### `CodingAgent.Ledger.Report` (`apps/coding_agent/lib/coding_agent/ledger/report.ex`)

`text/1` gives one section for each item of the goal, each a table of padded columns. `json/1` gives the same values with string keys, costs as numbers or null with `cost_unknown` and `cost_list`, and percentiles as integers or null. Every text read from the store is cleaned in `Report` itself: each invalid byte and each control character becomes `?`, so stored text cannot write escape codes to the terminal.

### `Mix.Tasks.Helyx.Stats` (`apps/coding_agent/lib/mix/tasks/helyx.stats.ex`)

`mix helyx.stats [--days n | --since YYYY-MM-DD] [--until YYYY-MM-DD] [--cwd dir] [--json]`. The window defaults to the last 30 days. `--since` is its day at 00:00 UTC, and `--until` is the day after its day at 00:00 UTC, so the day itself is in the window. The folder is `:sessions_dir` of `:coding_agent`, else `~/.helyx/sessions`. The task runs `app.config`, reads `<sessions_dir>/helyx.db` directly via `Helyx.Store.with_db/2`, and starts no application. A bad argument or a bad window prints one line on stderr, `helyx.stats: <reason>`, and stops Mix with status 1.

## Replaced mechanism

ADR 0016 §1 replaced per-session JSONL file walking with direct read-only WAL queries against `Helyx.Store` (`<sessions_dir>/helyx.db`) in `CodingAgent.Ledger`.

## Bounds

| What | Bound | Over the bound |
| ---- | ----- | -------------- |
| sessions read | `CodingAgent.Ledger.@max_files` (10,000), newest by `updated_at` | remaining sessions count in `skipped_files` |
| wall-time histogram | `CodingAgent.Ledger.@max_bucket` (40), so the map has a fixed size for any number of calls; the exact maximum is kept | every larger value uses the top bucket |
| window days | 1 to 3,650 (`Mix.Tasks.Helyx.Stats.@max_days`) | one line on stderr and status 1 |
| text from the store | each invalid byte and each control character becomes `?` (`CodingAgent.Ledger.Report`) | replacement character only |
| invalid entries | entries with a bad timestamp, message rejected by `Helyx.Store.Codec`, or invalid hook entry | counted in `skipped_entries` |

## Ownership

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
| -------- | ---------- | ------- | ---------------------- | -------------------------------- | ----------------- |
| SQLite read-only WAL connection | `Helyx.Store.with_db/2` | the process of the fold | closed in `with_db/2`'s `after` | NIF resource freed with the process | `after` always runs |

## Known ceiling

The wall time of a tool call is the time from the stored assistant message holding the call to its stored tool result. For concurrent calls it includes queue wait behind other calls, because `session_entries` does not record per-call start/end timestamps separately.

## Out of scope

- A separate rollup table or cache.
- A wire operation or a `helyx stats` command of the release CLI.
- Provider attempts and turn durations not persisted in `session_entries`.
- A TUI view of the ledger.
