# Coding agent (checkpoint one)

A terminal coding agent built on Helyx. It is the first product and it proves the substrate.

## Goal

Prompt the coding agent about a repository via the desktop/mobile client or `helyx -p`. It reads, edits, and runs shell commands in a loop. Output streams. Abort, steer, and follow-up work during a turn. The session resumes after a restart. One user: the author, on this repository.

## Shape

- Root `helyx` Mix project. Bundled server plugins live in `plugins/bundled` (app `helyx_plugins`), and the product lives in `apps/coding_agent`. Both depend on Helyx by path, and the coding agent depends on `helyx_plugins` (ADR 0005). No umbrella.
- Elixir 1.20 and OTP 28, pinned in `.tool-versions`. Started with a Mix task.

## Runtime

- Core starts as a child spec that takes the plugin list (`Helyx.Core.child_spec/1`). Each session process runs under Core's DynamicSupervisor and is found by id through Core's Registry.
- Each session has one hands process (`Helyx.Session.Hands`, ADR 0003). It runs each Helyx tool call and the provider process as Tasks.
- Each session has one provider process (`Helyx.Session.ProviderProcess`), a Task of the hands. Its protocol is in `docs/features/one-provider-path.md`.
- `Helyx.Session.Server.TurnLoop` owns the turn lifecycle in the session process: the turn states, the turn end, abort, steer, and the queues. The contract is in `docs/features/session-lifecycle.md`. The harness programs are in `docs/features/long-lived-harness.md`.

## Interfaces and bundled plugins

| Interface | Plugins in this checkpoint |
|---|---|
| Provider | `OpenAI` (the OpenAI wire format; serves the endpoints of `:openai_endpoints`, by default `openai/<model>` and `openrouter/<model>`, `openai-compatible.md`), `ClaudeCode` (one `claude` per session, stream-json over stdio, ADR 0007), `Codex` (one `codex app-server` per session, JSON-RPC over stdio), `Fake` (scripted, for tests) |
| Tool | `Read`, `Bash`, `Edit`, `Write` |
| ModelContext | `Default`: base prompt plus the global `~/.helyx/AGENTS.md`, then for each folder from the filesystem root down to the working directory the first of `AGENTS.override.md`, `AGENTS.md`, `CLAUDE.md` (`context-files.md`) |
| Compaction | `Summary`: a summary of the older part of the transcript when the context is almost full, and `/compact` (`summary-compaction.md`) |

A model is named by one string, `provider/model` (`Helyx.ModelRef`). `Helyx.Session.set_model/2` switches the model of a running session; its `@doc` states the errors and the turn that keeps the old model.

## Bounds

The bounds of the turn, the provider process, and the hands release are in `docs/features/session-lifecycle.md`. The bounds of the provider protocol are in `docs/features/one-provider-path.md`, and those of the harness programs in `docs/features/long-lived-harness.md`. The composer bounds are in `docs/features/multiline-composer.md`.

| What | Bound | Over the bound | Owner |
| --- | --- | --- | --- |
| server log file | while a detached `helyx serve` runs with `HELYX_SERVER_LOG`, the file handler `:helyx_server_log` writes to `<sessions_dir>/server.log` with a rotation threshold of 10,485,760 bytes, and keeps one older file, `server.log.0`. The handler writes a whole log record before it rotates, so a file can pass the threshold by one record | after the record that passes the threshold, the file becomes `server.log.0` and a new `server.log` starts; the lines of the earlier `server.log.0` are lost | `CodingAgent.LogFile` (`@max_log_bytes`) |
| server log path check | one `File.lstat/1` of `server.log` before the open, which does not follow a link and does not open the file; the open of a regular file or a new file is the open of `logger_std_h` | any other file type, or a failed open: no file log for the run | `CodingAgent.LogFile` |
| file read (read, edit, model context) | one regular file of at most 10,485,760 bytes, valid UTF-8 | an error; the model context leaves the file out | `Helyx.Text.read_file/1` (`@max_file_bytes`) |
| model context files together | 102,400 bytes (twice the tool result byte limit) after the base prompt, headings and separators included; the files nearest the working directory first | from the first file that does not fit, that file and every file farther away are left out | `Helyx.ModelContext.Default` (`@max_total_bytes`) |
| tool result text | 2,000 lines or 51,200 bytes of line content, on whole lines | read and the model context keep the head; bash and the harness providers keep the tail; one line over the byte limit is cut to it | `Helyx.Text.truncate/2` and `truncate/3` (`@max_lines`, `@max_bytes`) |
| read tool `offset` | a positive integer; missing or `null` is line 1 | an error result before the file is read | `offset/1` in `Helyx.Tool.Read` |
| bash output while the command runs | at most 409,600 bytes; past that, the last 204,800 bytes | older output is dropped, and the result says so | `Helyx.Tool.Bash.keep_tail/1` (`@keep_bytes`) |
| bash command | no NUL byte | an error result; nothing runs | `Helyx.Tool.Bash.run/2` |
| reason of a watchdog start that failed | 2,000 bytes of valid UTF-8: the tail of a failed `chdir`, `pipe`, or `fork`, the head of a text with no marker | the rest is dropped | `Helyx.Watchdog.start/4` (`@reason_max_bytes`) |
| watchdog marker | the marker line ends within the first 4,096 bytes of output | no command runs; the error says that the watchdog gave no marker | `Helyx.Watchdog.read_marker/4` (`@max_preamble_bytes`) |
| bash `timeout` argument | an integer from 1 to 600 seconds; missing or `null` is 120. With `background: true`, from 1 to 86,400; missing or `null` is 3,600 | an error result; nothing runs | `timeout/2` in `Helyx.Tool.Bash` (`@default_timeout_s`, `@max_timeout_s`, `@default_background_s`, `@max_background_s`) |
| live background bash runs of a session and their ends that no turn took | 16 (`@max_places` in `Helyx.Session.Background`) | an error result; nothing runs | hands (`docs/features/background-bash.md`) |
| background bash output file | 64 MiB (`@max_output_bytes` in `Helyx.Tool.Bash`) | the bytes past it are not written; the end says so | bash |
| bash `workdir` argument | a string with no NUL byte, expanded against the session folder with `Path.expand/2`; missing, `null`, or `""` is the session folder; a folder the watchdog cannot enter fails the start | an error result; nothing runs | `workdir/2` in `Helyx.Tool.Bash`, `docs/features/background-bash.md` |
| wait for a bash command | the `timeout` argument; then the release of an abort and a drain, within 15,500 ms (`docs/features/background-bash.md`) | an error result with the output so far | `Helyx.Watchdog.collect/4`, `Helyx.Watchdog.cancel/4`, `Helyx.Watchdog.Group.max_cancel_ms/0` |
| wait for the watchdog marker | unbounded, accepted | the turn abort kills the process group | `Helyx.Watchdog.read_marker/4` |
| wait for a killed process group | `:cancel`: TERM, a grace of 500 ms by default, KILL; `:deliver`: KILL; then at most 5,000 ms per wait, never past the release deadline | the handle stays unconfirmed | `Helyx.Watchdog.Group.release/4` (`@wait_ms`), `Helyx.Watchdog.grace_ms/0` |
| provider start request to the hands | no timer: the hands' release deadlines hold their answer (`docs/features/session-lifecycle.md`, "Bounds", #677) | none: the session takes calls while it waits | `Helyx.Session.Hands.start_provider/3` |
| wait to hold a handle | none, `:infinity` | an abort kills the tool Task, which ends the wait | `Helyx.Tool.hold/1` |
| session client calls | 5,000 ms each; `Helyx.Session.abort/1` has `:infinity` | the call exits the caller. The call carries its deadline, and a session that takes it at or past the deadline does not act on it (`docs/features/session-lifecycle.md`, "Late calls", #679) | `Helyx.Session` (`@call_timeout_ms`), `Helyx.Session.Server.Calls` |
| Core stop at the end of a server of this VM | `Supervisor.stop/1` with `:infinity`; each session has the shutdown `Helyx.Session.Server.Stop.shutdown_ms/0`, 30,000 ms | the supervisor kills the session | `CodingAgent.Serve.stop/1`, which `CodingAgent.Attach.serve/3` calls |
| event mailbox of a subscriber | 16,384 unacked events (`docs/features/replay-ring.md`) | ends subscription with `:slow` | `Helyx.Session.Server.Events` |
| session storage (`Helyx.Store`) | unified SQLite WAL database at `<sessions_dir>/helyx.db` (`PRAGMA journal_mode = WAL`, `synchronous = NORMAL`, `foreign_keys = ON`, `busy_timeout = 5000`); `_helyx_meta` component `'core'` version 2 (`sessions` with nullable `cwd` and `tools`, `session_entries` with unique `(session_id, message id)` index, and FTS5 `session_search`), shared with Hub (`'hub'` version 3). Sessions directory is created with mode `0700` when newly created | transient store-restart exits retry with bounded backoff (immediate + 20/50/100 ms); a write failure mid-session logs a warning, emits one `:notice`, and sets `persisting: false` | `Helyx.Store` |
| content blocks of one message in `Helyx.Store` | at most 1,024 blocks (`Helyx.Session.Turn.max_message_blocks/0`) per message | `Helyx.Store.Codec.decode/1` rejects messages over the block limit with `{:error, {:invalid_file, text}}` | `Helyx.Store.Codec` |
| resume id | valid UTF-8 of 1 to 256 bytes | from a provider, a malformed event; in the store, the label is not restored | `Helyx.Message.resume_id?/1` |
| prompt, steer, follow-up, and compaction text | at most 4,194,304 bytes (4 MiB), valid UTF-8. The size check runs first, then the UTF-8 check, both before the call to the session process, so the text enters no queue, no transcript, and no event | `{:error, :text_too_large}`, then `{:error, :invalid_utf8}`. The TUI shows `not sent: over 4 MiB`, as the footer reason for a message and as a notice for `/compact`, and keeps the text in the composer. Print mode cannot reach the bound: its stdin bound of 1 MiB and the OS bound on arguments keep its prompt under 4 MiB | `Helyx.Session.Input.text/1` (`@max_text_bytes`, `Helyx.Session.max_text_bytes/0`) |
| `cwd` at start and resume | a binary of valid UTF-8 with no NUL byte | `{:error, :invalid_cwd}`; nothing is created | `Helyx.Session.Input.cwd/1` |
| tool specs | a name of 1 to 52 bytes, each an ASCII letter, a digit, `_`, or `-`, and unique (`docs/features/mcp-client.md`, decision 8), a description of valid UTF-8, and `parameters` a map with string keys that `Helyx.Message.encoded_size/1` accepts | `{:error, {:bad_tool_spec, label}}` or `{:error, {:duplicate_tool_name, name}}` | `Helyx.Tool.specs/1` |
| tool checks | `check/0` returns `:ok`, or `{:error, reason}` with a reason of valid UTF-8 | `{:error, {:tool_unavailable, name, reason}}`; any other value raises in the caller of the start or resume, as a raising `check/0` does. An older Core gave such a value the reason "check/0 returned a bad value" | `Helyx.Tool.check_available/1` |
| model ref | valid UTF-8 of at most 256 bytes, `provider/model`, no whitespace and no Unicode category C character | `{:error, {:invalid_model_ref, ref}}` | `Helyx.ModelRef.parse/1` (`@max_bytes`) |
| Provider id | a binary, not shared with another provider | Core does not start: `{:invalid_provider_id, module}` or `{:duplicate_provider_id, id, [first, second]}` | `Helyx.Core.Plugins.provider_ids/1` |
| error line of a failed start or an ended session, after `helyx: ` | one line of at most 4,000 bytes of valid UTF-8, `could not start the agent: ` included | control characters and invalid bytes become `?`; the rest is dropped on a character boundary | `CodingAgent.error_text/1` |
| every tool result text: a tool, the hands' own error texts, and a provider's `tool_result` | valid UTF-8 of at most 65,536 bytes, notice included; each invalid sequence becomes U+FFFD before the cut, so the repair cannot pass the limit | the result becomes `[cut to <kept> of <total> bytes, start and end kept]`, head, `[… cut …]`, and tail; the turn goes on (#508). `Helyx.Store.Codec.decode/1` applies the same cut on resume | `Helyx.Message.cut_result/1` (`@max_result_bytes`), called by `Helyx.Session.Hands`, `Helyx.Session.Stream`, and `Helyx.Store.Codec` |
| integer in decoded JSON (providers, MCP, Store, asks, UI blocks) | 100 digits | rejected at decode (`Helyx.JSON.decode/1`) or JSON object validation (`Helyx.Session.Input.json_object/3` / `Helyx.UIBlock.check/1`); usage struct bounds still checked by `Helyx.Usage.valid?/1` | `Helyx.JSON.decode/1`, `Helyx.Session.Input`, `Helyx.UIBlock` |
| provider error text (`Helyx.ProviderError`: a harness error, an OpenAI error status and error-object fields) | 2,000 bytes | the rest is dropped | `Helyx.ProviderError.cap/1` |
| SSE line from the model gateway | 1,048,576 bytes | `{:error, {:line_over_limit, limit}}` ends the stream | `Helyx.Provider.OpenAI.Events` (`@max_line_bytes`) |
| tool calls of one response | 10,485,760 bytes; a call index from 0 to 10,000 | `{:error, {:tool_call_bytes_over_limit, limit}}`, or `{:error, {:bad_chunk, payload}}` for an index out of range | `Helyx.Provider.OpenAI.Events` (`@max_tool_call_bytes`, `@max_call_index`) |
| JSON number from the model gateway | an integer within `Helyx.JSON.decode/1`'s 100-digit bound (`{:error, {:integer_too_large, digits}}` past 100 digits; `docs/features/wire-protocol.md`, "Bounds") | in an SSE chunk, `{:error, {:bad_chunk, payload}}` halts the stream; in joined tool-call arguments, the call goes on with its raw text, as arguments that are not a JSON object, and Core fails the turn (`Helyx.Session.Stream.check/1`, `docs/features/one-provider-path.md`) | `Helyx.Provider.OpenAI.Events` |
| HTTP error response body | 2,000 bytes read for the `type` and `code` of an error object, the text bound of `Helyx.ProviderError` (#760) | the body is not text: a body cut at the bound does not decode, so the text is the status alone | `Helyx.ProviderError.max_text_bytes/0` |
| wait for the next chunk from the model gateway | 120,000 ms; the whole response is unbounded, accepted | the model call fails | `Helyx.Provider.OpenAI` (`@chunk_idle_ms`) |
| `:openai_req_options` env of `helyx_plugins` | a keyword list; it goes to Req after the options of the provider, so it can replace them, and Req merges it in its own order: a later key wins, `headers` merge by name, and the first `plugins` wins. The names and the values are Req's to check in the model call: an unknown name or a bad value fails the turn when Req raises, accepted as for the `req_options` of `:model_catalog` (#560, #571) | `{:error, {:bad_config, [:openai_req_options]}}` at the start of each model call, before any request | `Helyx.Provider.OpenAI.stream/4` |
| retries of a model request that fails before the stream starts (a 408, 409, 429, or 5xx, or a transport error; never after a 200) | 3 retries; each wait the first valid `retry-after-ms`, else the first valid `retry-after` (whole seconds or an HTTP date), else `min(0.5 * 2^n, 8)` s less up to 25% jitter; the abort kills any wait. `docs/research/retry-after.md` is the evidence for the three header forms: client support, with no run of the gateway that sent each form. A transport error is retried for every reason, and a wait for the response headers can take 120,000 ms on each of the 4 attempts, accepted | the last failure is the error. Req's `retry` is off and `http_errors` is `:return`, also against Req's `:default_options` (the `:openai_req_options` test seam can still override them), because Req's retry does not cancel the async body of a response it retries, and its own delay reads only `retry-after` on a 429 or 503 (#479). Req's `redirect` is off too: a 3xx is not followed and is the error of its status, so one attempt is one request. Helyx does not support a gateway that redirects; none is known, and each redirect would send the whole context again. Each attempt emits `[:helyx, :provider, :attempt]` with its decision (`docs/features/provider-telemetry.md`) | `Helyx.Provider.OpenAI` (`@max_retries`) |
| one wait that the server asks for | 60,000 ms; a delay value is a non-negative integer of at most 12 bytes or a future HTTP date, and any other value is skipped, a fractional one or a past date too | `{:error, {:retry_after_over_limit, status, delay_ms}}` at once, also after the last retry, with the body not read | `Helyx.Provider.OpenAI` (`@max_server_delay_ms`, `@max_delay_bytes`) |
| error text of a failed turn, in `turn_end`, `message_end`, and print notices | 4,000 bytes of valid UTF-8 | the rest is dropped on a character boundary | `Helyx.Reason.text/1` (ADR 0006 §2) |

## Ownership

When anything above a command dies, the command stops (ADR 0004). Inside the VM, work is linked to its owner, and the owner traps exits. At the OS boundary, the native POSIX C watchdog (`plugins/bundled/c_src/helyx_watchdog.c`, compiled to `priv/helyx_watchdog`) ties the life of a command to its port with no runtime `perl` requirement: without the compiled binary, `Helyx.Watchdog.check/0` fails the bash tool's `check/0` and `Helyx.HarnessIO.find/1`. The provider process and the prepare Task are in the Ownership table of `docs/features/session-lifecycle.md`, and the harness programs in that of `docs/features/long-lived-harness.md`.

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
| -------- | ---------- | ------- | ---------------------- | -------------------------------- | ----------------- |
| tool Task | hands | hands, linked | the result goes to the session | the link ends it with the hands | the cleanup request of the hands kills it (`Helyx.Session.Hands.request_cancel/2`) |
| command port | `Helyx.Watchdog.start/4`, in the tool Task | the Task, linked | closes when the watchdog exits | closes when the Task dies | closes when the Task is killed |
| command process group | the watchdog's fork, held with the hands before it runs | hands (the handle) and watchdog (the life) | `release/3` with `:deliver` | the closed port ends the watchdog's stdin: TERM, grace, KILL, reap | `release/3` with `:cancel` |
| watchdog process | `Port.open` in `Helyx.Watchdog.start/4`, held with the hands (`docs/features/tool-resource-release.md`) | the port | exits after it reaps the command. At a failed start, `Helyx.Watchdog.start/4` releases it and drops the hold when the release confirms it gone (`docs/features/tool-resource-release.md`, #802) | the closed port is its signal | after the command groups, the release waits for it, then KILLs it |
| the drop filter on `:default` and the rotating file handler `:helyx_server_log` on `server.log` | `CodingAgent.LogFile.run/2` when `HELYX_SERVER_LOG` is set | the VM | `after` removes the drop filter, flushes, and removes `:helyx_server_log` | `after` runs on raise/exit; a kill of the holder leaves the filter until the next run or VM exit | not changed by an abort |
| SQLite store connection (`Helyx.Store`) | `Helyx.Core` supervisor when `:sessions_dir` is configured | `Helyx.Store` GenServer | closed cleanly on Core stop | reopened by supervisor; SQLite WAL preserves committed rows | none |

A child that leaves its process group (`setsid`, `set -m`, `setpgrp`) is not released: a documented limit (`docs/features/tool-resource-release.md`).

## Transcript, store, and events

- Message shape and unified storage: see ADR 0001 and ADR 0016 §1.
- Events: see `Helyx.Event`.

### Unified SQLite store (`Helyx.Store`)

When `Helyx.Core` starts with `:sessions_dir` (default `~/.helyx/sessions`, created with mode `0700` when newly created), Core supervises a `Helyx.Store` GenServer managing `<sessions_dir>/helyx.db` in SQLite WAL mode (`PRAGMA journal_mode = WAL`, `synchronous = NORMAL`, `foreign_keys = ON`, `busy_timeout = 5000`). Offline readers such as `CodingAgent.Ledger` read the same database concurrently via `Helyx.Store.with_db/2`.

Schema (`_helyx_meta` component `'core'` = 2, shared with Hub `'hub'` = 3):

- **`sessions`**: `id` (primary key), `cwd`, `model`, `parent_session_id`, `parent_call_id`, `prompt`, `created_at`, `updated_at`, `tools` (nullable JSON array of allowed tool names), indexed by `(updated_at DESC, id DESC)` and `(cwd, updated_at DESC, id DESC)`. Child sessions started by the `agent` tool record `parent_session_id` and `parent_call_id` (derived id via `Helyx.Sessions.child_id/2`); top-level listings and newest-session resume exclude child sessions, while `--session <id>` opens them directly (`docs/features/agent-tool.md`).
- **`session_entries`**: `seq` (autoincrement primary key), `session_id` (foreign key to `sessions(id)` with `ON DELETE CASCADE`), `type`, `timestamp`, `payload` (JSON text), indexed by `(session_id, seq)` and a partial unique index `idx_session_entries_session_msg_id` on `(session_id, json_extract(payload, '$.id'))` for `message` entries so retried appends are idempotent. Entry types include `message`, `model_change`, `tools_change`, `resume_id`, `compaction`, `summary`, `system_prompt` (`docs/features/turn-record.md`), and `hook`.
- **`session_search`**: FTS5 virtual table indexing `user` and `assistant` message text, kept in sync via triggers.

Rules:

- **Export:** `Helyx.Store.export_markdown/2` exports a session transcript from SQLite on demand (ADR 0016 §1).
- **Content blocks and stop reasons (`Helyx.Store.Codec`):** `text`, `thinking` (without `signature`), and `tool_call` blocks; at most 1,024 blocks per message. `Helyx.Message.stop_reasons/0` owns the closed `stop_reason` set (`end_turn`, `tool_use`, `max_tokens`, `refused`, `aborted`, `error`).
- **Resume repair (`Helyx.Session.Transcript.repair/1`):** streamed partials are never stored; only closed messages are appended. On load, any open tool call without a matching result gets a derived interrupted result on read (never written), and orphan or duplicate tool results are dropped on read (`docs/features/interrupted-calls.md`).
- **Write failure resilience:** a write failure mid-session logs a warning, emits one `:notice` event, sets `persisting: false` in the snapshot, and lets the turn continue in memory without crashing the session.

## CLI and clients

The terminal UI (`plugins/tui`, `:helyx_tui`) was removed in #1144. The `helyx` CLI (`CodingAgent.CLI.main/1`, invoked by the release launcher or `mix helyx`) provides:

- `helyx code [directory]` / `helyx --app code [directory]` — launch the Tauri desktop app (`clients/desktop`) against the data folder server (`CodingAgent.AppLauncher`)
- `helyx serve [--host ip] [--port n] [--public host:port] [--model provider/model]` — run the headless server (`docs/features/serve.md`)
- `helyx pair --client name` — mint a one-time pairing link (`docs/features/pairing.md`)
- `helyx -p prompt [directory] [--model provider/model | --resume]` and `helyx -p prompt --session id` — one-shot print mode (`docs/features/print-mode.md`)
- `helyx --list [--all] [directory]` — read saved sessions directly from `<sessions_dir>/helyx.db` (`docs/features/session-list.md`)
- `helyx`, `helyx --help`, `helyx --version` — usage and build version

`CodingAgent.error_text/1` formats errors into one cleaned line of at most 4,000 bytes of valid UTF-8 after `helyx: `. `CodingAgent.CLI` reads the data directory from `:sessions_dir` in `:coding_agent` application env (default `~/.helyx/sessions`).

## Log file routing (`CodingAgent.LogFile`)

When `helyx serve` runs detached with `HELYX_SERVER_LOG`, `CodingAgent.LogFile.run/2` validates the path with `File.lstat/1` (rejecting non-regular files and symlinks), attaches `:helyx_server_log` (`:logger_std_h` with 10 MiB rotation and one backup file), and adds a drop filter on `:default` so logs do not bypass rotation via stderr. On exit, `after` removes the drop filter, flushes `:helyx_server_log`, and removes it.

## Out of scope

MCP, sub-agents, permission prompts, plan mode, todos, branching, editing queued messages, queue persistence, remote hands, packaging, Anthropic API key provider, a dedicated ls tool, skills discovery.
