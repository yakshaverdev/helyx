# Session list and resume by id

## Goal

The user sees the earlier sessions on the command line and resumes one by its id (#489). Before this, `--resume` resumed only the newest session of a folder, and the user could not see or pick another one.

User stories:

1. `helyx --list` prints the sessions of the folder (the directory argument or the current folder), newest first. Each line has the id, the time of the last activity, the model, and the first prompt.
2. `helyx --list --all` prints the sessions of every folder, with the folder on each line.
3. `helyx --session <id>` resumes that session in the folder that its header names, wherever the user starts it.
4. `helyx --resume` keeps its meaning: the newest session of the folder.

Decisions:

- **New switches.** `helyx sessions` already means "start in the folder `sessions`", and `helyx --resume foo` already means "the newest session of the folder `foo`". So the list and the resume by id get their own switches: `--list`, `--all`, and `--session <id>`.
- **Storage (`Helyx.Store`, ADR 0016 §1).** Sessions are stored in `<sessions_dir>/helyx.db` (`sessions` and `session_entries` tables in WAL mode) rather than per-session JSONL files. `Helyx.Sessions.list_saved/2` queries `Helyx.Store.list_saved/4` directly using indexes on `(updated_at DESC, id DESC)` and `(cwd, updated_at DESC, id DESC)`, returning `%Helyx.Sessions.Summary{id, cwd, model, mtime, prompt}` pages with cursor pagination (`<updated_at>:<id>`).
- **Empty sessions and children.** Sessions with no messages are excluded from `--list` and `--resume`. Child sessions (with `parent_session_id` set, `docs/features/agent-tool.md`) are also excluded from `--list` and `--resume`, while `--session <id>` opens them directly.
- **Folder (owner, 2026-10-13).** A session resumed by id runs in its stored `cwd`. The command line checks that this folder exists and is absolute before the TUI or print run starts; otherwise it prints `not a directory: "<folder>"` (after the clean pass and folder width).
- **Last activity (`mtime`).** Stored in `sessions.updated_at` (POSIX seconds, `>= 0`).
- **The model and first prompt.** Stored on the `sessions` row (`model`, updated on model change, and `prompt`, captured from the first user message).
- **The terminal is a boundary for stored text.** Before a line is printed, each field gets the clean pass of `Helyx.TUI.SessionList.one_line/1`: a whitespace run becomes one space, and control/format characters become `?`.

## Interface changes

- `Helyx.Store.list_saved/4`, `Helyx.Store.pick/3`, and `Helyx.Store.load_session/3` back `Helyx.Sessions.list_saved/2` and `Helyx.Session.resume/2`.
- `CodingAgent.print/3`: `:resume` is `true` (the newest non-empty session of `:cwd`) or a session id, and `--session` runs in the stored folder returned by the server.
- `CodingAgent.CLI`: the switches `--list`, `--all`, and `--session <id>`.
  - `--list` combines only with `--all` or a directory argument. `--all` needs `--list` and does not combine with a directory argument.
  - `--session` does not combine with `--model`, `--resume`, `--list`, or a directory argument. `--model` with `--resume` stays an error.
  - `--version` skips these checks, as it skips the others.
  - `--list` asks the server of the data folder for one page of 256 sessions over the wire (`Helyx.Client.Wire.Connection.list_saved/2`), prints each line, and ends the connection. It starts a server when none runs, as `helyx` with no `-p` does, and returns 0, also when no session is listed.
  - The errors of `--session`: `no session "<id>"` for `not_found`, `not a directory: "<folder>"` for the stored folder, and the error line of a failed start for other errors.

## Replaced mechanism

ADR 0016 §1 replaced the per-file JSONL scanner (`Helyx.Session.File.Scan`) with indexed SQLite queries in `Helyx.Store`. The CLI reads saved sessions exclusively over the wire (`Helyx.Client.Wire.Connection.list_saved/2`) rather than scanning disk directly.

## Bounds

| What | Bound | Over the bound | Where |
| ---- | ----- | -------------- | ----- |
| saved page size | 1 to 256 items (`--list` requests 256) | `{:error, :invalid_limit}` | `Helyx.Sessions.list_saved/2` / `Helyx.Store.list_saved/4` |
| lines printed | at most 256 per `--list` call | n/a | `CodingAgent.CLI` |
| first prompt on screen | 60 code points after the clean pass | cut at 60 code points | `Helyx.TUI.SessionList.line/2` |
| model on screen | 40 code points after the clean pass | cut at 40 code points | `Helyx.TUI.SessionList.line/2` |
| folder on screen (`--all`, and the error of `--session`) | the last 80 code points after the clean pass | start is cut | `Helyx.TUI.SessionList.line/2` |
| session id of `--session` | 12 URL-safe characters (`Helyx.Session.Id`) | `not_found` / error line | `Helyx.Store` |

## Ownership

No per-file handles: queries run through `Helyx.Store`'s supervised SQLite WAL connection.

## Out of scope

- `/new` and `/resume` inside the TUI (#551).
- Session names, a tree view, branching, fork.
- Deleting empty session files.
- The current model in the list: it needs the whole file.
