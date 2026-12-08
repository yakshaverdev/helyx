# Search tools: `grep` and `find`

## Goal

The agent searches a repository many times in one task. Before this change each
search was a `bash` call: a `bash` call can do anything, so an approval rule
cannot allow it without a prompt, and its result is one tail of the command's
output (`Helyx.Text.truncate/2`), with no count of the matches that it leaves
out. With `grep` and `find`, a product allows the two read-only tools once, and
the agent searches with no prompt, with each line cut, and with a count of what
the result does not show.

Decisions:

1. **Thin `rg` (ripgrep) wrapper** (ADR 0005, ADR 0016). `Helyx.Tool.Grep` and `Helyx.Tool.Find` are bundled plugins sharing `Helyx.Search` (`@moduledoc false`), which shells out to `rg` on `PATH` (returning an error if `rg` is missing) under a 10,000 ms deadline (`Task.shutdown/2` on timeout).
2. **Path rules match `read`.** `path` is expanded against the session folder with `Path.expand/2`; NUL bytes are refused, and absolute paths or `..` outside the folder follow the same rules as `read`. A product that restricts search roots uses approval hooks.
3. **`.gitignore` + fixed skip globs.** Because `rg` drives the traversal, searches automatically respect repository `.gitignore` rules and also pass negative globs skipping `.git`, `_build`, `deps`, `node_modules`, `target`, and `.elixir_ls`.
4. **Bounded execution and output.** `rg` runs with `--max-filesize 2097152` (2 MiB), `--sort=path`, `--color=never`, and a 10,000 ms deadline (`Helyx.Search.deadline_ms/1`). Each shown line is cut at `max_line_bytes/0` (500 bytes) on a UTF-8 boundary with `…`, and total formatted output fits within `Helyx.Search.budget/0` (below `Helyx.Message.max_result_bytes/0`, leaving room for summary counts).
5. **Globs handled by `rg --glob`.** Both `grep` (optional `glob`) and `find` (required `glob`, running `rg --files`) delegate glob matching directly to ripgrep.
6. **`grep` output.** Runs `rg --no-heading --with-filename --line-number --color=never --sort=path` with optional `--ignore-case`, `-C <context>` (`0..5`), and `--glob`. Formats matches up to `limit` (`1..1000`, default `100`) and byte budget, appending a count line when matches are cut; empty output returns `"no match"`.
7. **`find` output.** Runs `rg --files --color=never --sort=path --glob <glob>` on the target directory, returning sorted file paths up to `limit` (`1..2000`, default `200`) and byte budget with a count line when cut; empty output returns `"no match"`.

## Interface changes

- `Helyx.Tool.Grep`: the tool `grep`; `concurrent?/0` is `true`. Arguments:
  `pattern` (required), `path` (optional; a file or a folder; the session folder
  by default), `glob` (optional), `ignore_case` (optional, default `false`),
  `context` (optional, 0 to 5 lines, default 0), `limit` (optional, 1 to
  `max_grep_limit/0`, default `default_grep_limit/0`).
- `Helyx.Tool.Find`: the tool `find`; `concurrent?/0` is `true`. Arguments:
  `glob` (required), `path` (optional folder; the session folder by default),
  `limit` (optional, 1 to `max_find_limit/0`, default `default_find_limit/0`).
- `Helyx.Search`: the helper (`@moduledoc false`). Exposes `grep/2`, `find/2`, and the bound functions (`max_pattern_bytes/0`, `max_glob_bytes/0`, `max_context_lines/0`, `max_grep_limit/0`, `default_grep_limit/0`, `max_find_limit/0`, `default_find_limit/0`, `max_entries/1`, `max_file_bytes/0`, `max_line_bytes/0`, `budget/0`, `deadline_ms/1`).
- `Helyx.Tool.Args`: the schema keyword `additionalProperties`, a boolean, on
  an object. With `false`, an argument key outside `properties` is an error,
  `"<key> is not an argument"`. A value that is not a boolean, or the keyword
  on a type that is not an object, raises at the first call, as an unknown
  keyword does. Both new tools declare `false`. A tool that does not declare it
  keeps its arguments, unknown keys included, as before.
- `CodingAgent.plugins/0` adds the two tools.
- The tests of the bundled tools that list the tool names and the concurrent
  tools add the two names (`plugins/bundled/test/helyx/tool/bundled_names_test.exs`,
  `plugins/bundled/test/helyx/tool/read_test.exs`).
- `docs/features/coding-agent.md`, "Out of scope": `grep` and `find` are no
  longer out of scope; `ls` stays out.

## Replaced mechanism

None. The tools are new; `bash` stays. The `additionalProperties` keyword is
new to `Helyx.Tool.Args`, and no tool declared it before, so every existing
tool checks its arguments as before.

## Bounds

| What | Bound | Over the bound | Where |
| ---- | ----- | -------------- | ----- |
| `pattern` | a string of at most `Helyx.Search.max_pattern_bytes/0` (1,000) bytes; required | an error result; nothing runs | `parameters/0` of `Helyx.Tool.Grep`, checked by `Helyx.Tool.Args` |
| `glob` | a string of at most `Helyx.Search.max_glob_bytes/0` (256) bytes | an error result | `parameters/0` of both tools |
| `context` | an integer from 0 to `Helyx.Search.max_context_lines/0` (5); missing or `null` is 0 | an error result | `parameters/0` of `Helyx.Tool.Grep` |
| `grep` `limit` | an integer from 1 to `Helyx.Search.max_grep_limit/0` (1,000); default `100` | an error result | `parameters/0` of `Helyx.Tool.Grep` |
| `find` `limit` | an integer from 1 to `Helyx.Search.max_find_limit/0` (2,000); default `200` | an error result | `parameters/0` of `Helyx.Tool.Find` |
| `path` | no NUL byte; resolved via `Path.expand/2` against `cwd` | an error result | `Helyx.Search.grep/2`, `find/2` |
| an argument key outside `properties` | none | an error result, `"<key> is not an argument"` | `Helyx.Tool.Args` with `additionalProperties: false` |
| the wait of a search | `Helyx.Search.deadline_ms/1` (10,000 ms) | search Task killed and error returned | `Helyx.Search` |
| a file that `grep` reads | `Helyx.Search.max_file_bytes/0` (2 MiB, passed as `rg --max-filesize`) | skipped by `rg` | `Helyx.Search.grep/2` |
| one shown line | `Helyx.Search.max_line_bytes/0` (500 bytes), cut at a character boundary | cut with `…` | `Helyx.Search` |
| the result text | `Helyx.Search.budget/0` bytes under `Helyx.Message.max_result_bytes/0` | later matches/paths omitted with count line | `Helyx.Search` |

The counts of a last line are `10` digits or fewer: `max_entries/1` and the
matches of one walk are below 4,294,967,296, and one match is at most
`max_line_bytes/0` plus its path. The last lines fit the room that `budget/0`
holds back from `Helyx.Message.max_result_bytes/0`.

## Ownership

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
| -------- | ---------- | ------- | ---------------------- | -------------------------------- | ----------------- |
| search Task & `rg` subprocess | `Helyx.Search.grep/2` and `find/2` | the tool Task | subprocess exits and Task returns result | link/port teardown closes subprocess | `Task.shutdown(:brutal_kill)` at deadline or turn abort |

## Out of scope

- A `ls` tool (`docs/features/coding-agent.md` keeps it out of scope).
- Binary files and archive members.
- Pagination offsets inside `grep` results.
- Custom TUI or client-kit rendering (results render as standard tool text).
