# Session list and resume by id

## Goal

The user sees the earlier sessions on the command line and resumes one by its id (#489). Before this, `--resume` resumed only the newest session of a folder, and the user could not see or pick another one.

User stories:

1. `helyx --list` prints the sessions of the folder (the directory argument or the current folder), newest first. Each line has the id, the time of the last activity, the model, and the first prompt.
2. `helyx --list --all` prints the sessions of every folder, with the folder on each line.
3. `helyx -p prompt --session <id>` resumes that session in the folder that its header names, wherever the user starts it.
4. `helyx -p prompt --resume [directory]` continues the newest session of the folder.

Decisions:

- **New switches.** `--list`, `--all`, and `--session <id>` give explicit session listing and selection.
- **Storage (`Helyx.Store`, ADR 0016 §1).** Sessions are stored in `<sessions_dir>/helyx.db` (`sessions` and `session_entries` tables in WAL mode) rather than per-session JSONL files. `Helyx.Sessions.list_saved/2` queries `Helyx.Store.list_saved/4` directly using indexes on `(updated_at DESC, id DESC)` and `(cwd, updated_at DESC, id DESC)`, returning `%Helyx.Sessions.Summary{id, cwd, model, mtime, prompt}` pages with cursor pagination (`<updated_at>:<id>`).
- **Direct offline listing (#1144).** `helyx --list` opens `<sessions_dir>/helyx.db` directly in read-only WAL mode via `Helyx.Store.with_db/2`, verifies the Core schema version (`Helyx.Store.Sqlite.check_schema/1`), and calls `Helyx.Store.list_saved/4` (limit 256) without starting Core, Hub, or the WebSocket transport. A missing `helyx.db` prints nothing and exits 0; non-regular files, permission errors, damaged databases, or incompatible schema versions print `helyx: could not list the sessions: ...` and exit 1.
- **Empty sessions and children.** Sessions with no messages are excluded from `--list` and `--resume`. Child sessions (with `parent_session_id` set, `docs/features/agent-tool.md`) are also excluded from `--list` and `--resume`, while `-p --session <id>` opens them directly.
- **Folder (owner, 2026-10-13).** A session resumed by id runs in its stored `cwd`. The command line checks that this folder exists and is absolute before the print run starts; otherwise it prints `not a directory: "<folder>"` (after the clean pass and folder width).
- **Last activity (`mtime`).** Stored in `sessions.updated_at` (POSIX seconds, `>= 0`).
- **The model and first prompt.** Stored on the `sessions` row (`model`, updated on model change, and `prompt`, captured from the first user message).
- **The terminal is a boundary for stored text.** Before a line is printed, each field gets the clean pass of `CodingAgent.SessionList.one_line/1`: a whitespace run becomes one space, and control/format characters become `?`.

## Interface changes

- `Helyx.Store.list_saved/4`, `Helyx.Store.pick/3`, and `Helyx.Store.load_session/3` back `Helyx.Sessions.list_saved/2`, `Helyx.Session.resume/2`, and offline `helyx --list`.
- `CodingAgent.print/2`: `:resume` is `true` (the newest non-empty session of `:cwd`) or a session id, and `--session` runs in the stored folder returned by the server.
- `CodingAgent.CLI`: the switches `--list`, `--all`, and `--session <id>`.
  - `--list` combines only with `--all` or a directory argument. `--all` needs `--list` and does not combine with a directory argument.
  - `--session` needs `--print` and does not combine with `--model`, `--resume`, `--list`, or a directory argument. `--model` with `--resume` stays an error.
  - `--version` and `--help` skip these checks.
  - `--list` reads up to 256 sessions directly from `<sessions_dir>/helyx.db` via `Helyx.Store.with_db/2`, prints each line with `CodingAgent.SessionList.line/2`, and exits 0.
  - The errors of `-p --session`: `no session "<id>"` for `not_found`, `not a directory: "<folder>"` for the stored folder, and the error line of a failed start for other errors.

## Replaced mechanism

ADR 0016 §1 replaced the former per-file JSONL scanner with indexed SQLite queries in `Helyx.Store`. #1144 removed `plugins/tui` and switched `--list` from booting/attaching to a server over the wire to direct read-only SQLite reads via `Helyx.Store.with_db/2`.

## Bounds

| What | Bound | Over the bound | Where |
| ---- | ----- | -------------- | ----- |
| saved page size | 1 to 256 items (`--list` requests 256) | `{:error, :invalid_limit}` | `Helyx.Sessions.list_saved/2` / `Helyx.Store.list_saved/4` |
| lines printed | at most 256 per `--list` call | n/a | `CodingAgent.CLI` |
| first prompt on screen | 60 code points after the clean pass | cut at 60 code points | `CodingAgent.SessionList.line/2` |
| model on screen | 40 code points after the clean pass | cut at 40 code points | `CodingAgent.SessionList.line/2` |
| folder on screen (`--all`, and the error of `--session`) | the last 80 code points after the clean pass | start is cut | `CodingAgent.SessionList.line/2` |
| session id of `--session` | 12 URL-safe characters (`Helyx.Session.Id`) | `not_found` / error line | `Helyx.Store` |

## Ownership

No per-file handles: server queries run through `Helyx.Store`'s supervised SQLite WAL connection, and offline `--list` opens and closes one read-only SQLite connection in `Helyx.Store.with_db/2`.

## Out of scope

- Session names, a tree view, branching, fork.
- Deleting empty session files.
- The current model in the list: it needs the whole file.
