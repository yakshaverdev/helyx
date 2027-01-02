# Wire Protocol (Protocol 1)

Clients connect to `Helyx.Transport.WebSocket` over WebSocket using UTF-8 JSON text frames.

## Handshake & auth

1. Server sends `{"type": "challenge", "nonce": "<base64>"}` immediately after upgrade.
2. Client replies within 5 s with `{"type": "hello", "protocol": 1, ...}` carrying `proof` (HMAC over the nonce when a server token is set) or Ed25519 pairing credentials (`pair` / `signature`).
3. Server responds with `{"type": "welcome", "protocol": 1, "extensions": [...]}` on success, sends `{"type": "refused", "code": "protocol", "server_protocol": 1}` and closes with `4426` on protocol mismatch, or closes with `4401` (auth failed), `4400` (bad frame), `4413` (oversized pre-auth frame), or `4503` (authority unavailable).
4. Optional `:origins` allowlists enforce browser `Origin` checks on any listener; remote listeners require authentication.

## Remote TLS & device pairing

Remote Desktop and Mobile clients connect over built-in TLS using single-use `helyx-pair:1:...` links (created via `pair.create`, Desktop Settings → Servers & Devices, or `helyx pair --client <name>` on a server started with `helyx dev --public` or `--public <host>:<port>`):

1. `helyx dev --public` (or `--public` / `HELYX_PUBLIC_*`) loads or generates a self-signed TLS certificate and a stable persisted port under `<data_dir>/tls/` and starts a TLS WebSocket listener. Each pairing link carries the primary public address (`a`), optional LAN/Tailscale fallback routes (`r`), the SHA-256 pin (`p`) of the server's DER-encoded SubjectPublicKeyInfo (SPKI), a short-lived one-time token (`t`), kind (`k`), and client name (`n`).
2. The client scans a QR code, pastes the `helyx-pair:1:...` link, or opens a `helyx://pair?link=...` deep link; `clients/rust/core` + `net` connects over TLS (trying primary then fallback routes), verifies the server's SPKI pin against the link, generates an Ed25519 keypair, and registers its public key in `hello.pair` using the one-time token.
3. Paired credentials and fallback routes are stored locally (`0600` JSON `FileStore` on Desktop; OS Keychain / EncryptedSharedPreferences on Mobile). Re-pairing with the same SPKI pin updates the saved address and routes without losing the peer name.

## Request / reply & streaming

- **Requests:** `{"type": "req", "id": "<string>", "op": "<name>", "params": {...}}`
- **Replies:** `{"type": "res", "id": "<string>", "ok": true, "result": {...}}` or `{"type": "res", "id": "<string>", "ok": false, "error": {"code": "<error_code>", "text": "..."}}`
- **Core ops:** `sessions.live`, `sessions.saved`, `start`, `resume`, `fork`, `subscribe`, `unsubscribe`, `prompt`, `steer`, `follow_up`, `abort`, `stop`, `answer`, `history`, `providers.list`, `set_model`, `set_mode`, `commands.list`, `compact`, `records.subscribe`, `records.unsubscribe`, plus Hub/pairing and optional extension ops (`worktrees.*`, `git.*`, `checkpoints.*`, `mobile.*`).
- **Subscriptions & acks:** `subscribe` returns a `snapshot` (or `replay` events when resuming with `after: {instance_id, seq}`), followed by `{"type": "event", "sub": "...", "event": {"seq": N, ...}}` frames and `session_end`. Clients send separate `{"type": "ack", "sub": "...", "seq": N}` frames for back-pressure; unacked buffers past the limit close with `4408`.
- **Keepalive:** Server pings every 15 s and closes idle connections after 45 s (`4408`).

## Bounds & conformance fixtures

All numeric limits (frame size 25 MiB, pre-auth 64 KiB, 64 connections, 16 in-flight requests, 16 subscriptions, UI block 64 KiB, deadlines, and error codes) live in one source of truth:

- `test/fixtures/wire/bounds.json` (mirrored at `plugins/bundled/priv/wire/bounds.json`)
- `test/fixtures/wire/client_frames.json` — server conformance cases
- `test/fixtures/wire/server_frames.json`, `folds.json`, `records.json` — client conformance cases

See `test/fixtures/wire/README.md` for how Elixir, Rust, and TypeScript test suites run them.

## Schema

<!-- wire-schema:start -->
```text
protocol 1

notation: {k: T} an object; k? may be absent (absent = null or false);
  T | U either; [T] a list; "x" that string; int a JSON integer >= 0;
  number a JSON number >= 0; id a string of 1 to 64 bytes;
  base64 a string of RFC 4648 base64;
  name a string of 1 to 64 bytes of a-z, 0-9, and _; json any JSON value

# client to server
hello   = {type: "hello", protocol: int, proof?: base64, token?: id,
           role?: "client", client?: name,
           pair?: {proof: base64, public_key: base64, signature: base64},
           signature?: base64}
req     = {type: "req", id: id, op: op, params: object}
ack     = {type: "ack", sub: string, seq: int}

# server to client
challenge   = {type: "challenge", nonce: base64}
welcome     = {type: "welcome", protocol: int, extensions?: [name]}
refused     = {type: "refused", code: "protocol", server_protocol: int}
res         = {type: "res", id: id, ok: true, result: object}
            | {type: "res", id: id, ok: false, error: error}
event_frame = {type: "event", sub: string, event: event}
session_end = {type: "session_end", sub: string, reason: "stopped" | "crashed"}
record_frame  = {type: "record", change: record_change}
records_frame = {type: "records", records: [record], more: bool}
records_end   = {type: "records_end"}

# extension ops (ext_op and optional extensions) may return ext_error_code
error          = {code: error_code | ext_error_code, text: string}
ext_error_code = string (1 to 64 printable non-space ASCII bytes without ':')
ext_op         = string (1 to 128 bytes, non-empty extension op not colliding with a core op)
error_code = "unknown_op" | "bad_params" | "busy" | "timeout" | "failed"
           | "session_not_found" | "too_many_sessions" | "too_many_subscriptions"
           | "unknown_sub" | "instance_changed" | "unknown_message"
           | "invalid_cwd" | "invalid_model_ref" | "unknown_provider"
           | "not_found" | "start_failed"
           | "invalid_utf8" | "invalid_origin" | "queue_full" | "turn_running" | "turn_suspended"
           | "text_too_large" | "invalid_answer" | "not_waiting"
           | "forbidden" | "too_many_projects"
           | "unknown_project"
           | "too_many_schedules" | "unknown_schedule"
           | "too_many_event_subscriptions" | "unknown_subscription"
           | "too_many_links" | "no_public_listener"
           | "unavailable"

op = "sessions.live" | "providers.list" | "commands.list" | "sessions.saved" | "start" | "resume" | "fork" | "subscribe"
   | "unsubscribe" | "history" | "prompt" | "steer" | "follow_up"
   | "abort" | "set_model" | "set_mode" | "compact" | "stop" | "answer"
   | "pair.create" | "pair.revoke" | "pair.list"
   | "hub.records.get" | "hub.records.update" | "hub.records.delete"
   | "hub.records.search" | "hub.projects.list" | "hub.projects.create"
   | "hub.projects.update" | "hub.projects.delete"
   | "hub.schedules.list" | "hub.schedules.create" | "hub.schedules.delete"
   | "hub.subscriptions.list" | "hub.subscriptions.create" | "hub.subscriptions.delete"
   | "session.organize"
   | "records.subscribe" | "records.unsubscribe"
   | "sessions.search" | "session.aside" | "session.handoff"
   | ext_op

params.sessions.live   = {}
params.providers.list  = {}
params.commands.list   = {cwd?: string, provider?: string}
params.sessions.saved  = {cwd?: string, after?: string, limit?: int}
params.start           = {cwd?: string | null, model?: string, effort?: string,
                          permission_mode?: permission_mode,
                          interaction_mode?: interaction_mode}
params.resume          = {id: string} | {cwd: string}
params.fork            = {session: string, at?: string, cwd?: string | null,
                          model?: string, effort?: string,
                          permission_mode?: permission_mode,
                          interaction_mode?: interaction_mode}
params.subscribe       = {session: string, tail?: int,
                          after?: {instance_id: string, seq: int}, answers?: bool}
params.unsubscribe     = {sub: string}
params.history         = {session: string, instance_id: string,
                          before: string, limit?: int}
# at least one of text or non-empty content is required
params.prompt          = {session: string, text?: string, content?: [user_block],
                          origin?: product_origin}
params.steer           = params.prompt
params.follow_up       = params.prompt
params.abort           = {session: string}
params.set_model       = {session: string, model: string, effort?: string}
params.set_mode        = {session: string, permission_mode?: permission_mode,
                          interaction_mode?: interaction_mode}
permission_mode        = "supervised" | "auto_accept_edits" | "auto" | "full_access"
interaction_mode       = "default" | "plan"
params.compact         = {session: string, text?: string}
params.stop            = {session: string}
params.answer          = {session: string, ask_id: string, answer: object}
params.pair.create     = {kind: "client", name: name}
params.pair.revoke     = {kind: "client", name: name}
params.pair.list       = {}
product_origin         = {kind: "product", id: string}
params.hub.records.get     = {session: string}
params.hub.records.update  = {session: string, title?: string, labels?: [string],
                              project?: string | null, archived?: bool}
params.hub.records.delete  = {session: string}
params.hub.records.search  = {query?: string, labels?: [string], project?: string,
                              archived?: bool, after?: string, limit?: int}
params.hub.projects.list   = {}
params.hub.projects.create = {name: string, icon?: string | null}
# at least one of name and icon; icon: null clears it
params.hub.projects.update = {project: string, name?: string, icon?: string | null}
params.hub.projects.delete = {project: string}
params.hub.schedules.list   = {session?: string}
# at with no rule; timezone with local_time, and no every; at, with a rule, the earliest run
params.hub.schedules.create = {session: string, at?: int, every?: int, prompt: string,
                               timezone?: string, local_time?: string, weekdays?: [int]}
params.hub.schedules.delete = {schedule: string}
params.hub.subscriptions.list   = {session?: string}
params.hub.subscriptions.create = {session: string, prompt: string, label?: string}
params.hub.subscriptions.delete = {subscription: string}
# snoozed_until with "snooze" only, and required there; seq with "mark_read" only
params.session.organize = {session: string,
                           action: "pin" | "unpin" | "snooze" | "unsnooze" | "settle"
                                 | "reopen" | "archive" | "mark_read",
                           snoozed_until?: int, seq?: int}
params.records.subscribe    = {}
params.records.unsubscribe  = {}
params.sessions.search      = {query: string, cwd?: string, limit?: int}
params.session.aside        = {session: string, text: string, model?: string}
params.session.handoff      = {session: string, goal?: string, model?: string}

result.sessions.live  = {sessions: [live_session]}
result.providers.list = {providers: [provider]}
result.commands.list  = {commands: [slash_command]}
result.sessions.saved = {items: [saved_session], next: string | null}
result.start          = {session: string}
result.resume         = {session: string}
result.fork           = {session: string}
result.subscribe      = {sub: string, replay: [event]} | {sub: string, snapshot: snapshot}
result.history        = {messages: [message], older: int, next: string | null}
result.unsubscribe, result.prompt, result.steer, result.follow_up,
result.abort, result.set_model, result.set_mode, result.compact, result.stop,
result.answer = {}
result.pair.create         = {link: string, expires_ms: int}
result.pair.revoke         = {}
result.pair.list           = {peers: [peer]}
result.hub.records.get, result.hub.records.update = {record: record}
result.hub.records.search  = {items: [record], next: string | null}
result.hub.projects.list   = {projects: [project]}
result.hub.projects.create, result.hub.projects.update = {project: project}
result.hub.records.delete, result.hub.projects.delete = {}
result.hub.schedules.list   = {schedules: [schedule]}
result.hub.schedules.create = {schedule: schedule}
result.hub.schedules.delete = {}
result.hub.subscriptions.list   = {subscriptions: [subscription]}
result.hub.subscriptions.create = {subscription: subscription, secret: string, path: string}
result.hub.subscriptions.delete = {}
result.session.organize    = {record: record}
result.records.subscribe   = {records: [record], more: bool}
result.records.unsubscribe = {}
result.sessions.search     = {items: [search_hit]}
result.session.aside       = {text: string}
result.session.handoff     = {prompt: string, source_session: string}

live_session  = {id: string, instance_id: string, cwd: string | null, model: string,
                 status: "idle" | "running"}
saved_session = {id: string, cwd: string | null, model: string, mtime: int, prompt: string}
search_hit    = {id: string, cwd: string | null, model: string, mtime: int, snippet: string}
provider      = {id: string, kind: "api" | "harness", available: bool, models: [string],
                 model_info?: [model_info],
                 reason?: "not_found" | "unauthenticated" | "no_models" | "unavailable"}
slash_command = {name: string, description: string, hint?: string,
                 source: "skill" | "command" | "harness"}
model_info    = {id: string, display_name: string, billing: "subscription" | "api" | "unknown",
                 context_window: int | null, effort_levels: [string],
                 default_effort: string | null}
peer          = {kind: "client", name: name, created_at: int, connected: bool}

record   = {session: string, project: string | null, title: string,
            labels: [string], archived: bool,
            created_at: int, updated_at: int, cwd: string | null, model: string,
            prompt: string, active_at: int, parent: parent | null,
            status: "idle" | "running" | "waiting" | "stopped",
            pinned: bool, snoozed_until: int | null, settled_at: int | null,
            archived_at: int | null, last_read_seq: int,
            inbox: "working" | "waiting" | "active" | "settled" | "archived",
            unread: bool}
# the link of a child to the call that started it, of a thread to its session, or of a fork to its source session
parent   = {session: string, kind: "child" | "thread" | "fork"}
record_change = {kind: "new" | "changed", record: record}
              | {kind: "removed", session: string}
project  = {id: string, name: string, icon: string | null, created_at: int}
# timezone: an IANA name; local_time: "HH:MM"; weekdays: 1 is Monday to 7 Sunday
schedule = {id: string, session: string, at: int, every: int | null, prompt: string,
            pending: bool, last_at: int | null,
            last_outcome: "delivered" | "missed" | "refused" | "unconfirmed" | null,
            timezone: string | null, local_time: string | null, weekdays: [int] | null}
# an event subscription: `path` is `/hooks/<id>`; no item of a list holds its secret
subscription = {id: string, session: string, label: string, template: string,
                created_at: int, pending: bool, last_at: int | null,
                last_outcome: "delivered" | "missed" | "refused" | "unconfirmed" | null,
                path: string}

snapshot = {instance_id: string, seq: int, messages: [message], older: int,
            turn: turn | null, model: string, queue: queue, persisting: bool,
            permission_mode?: permission_mode, interaction_mode?: interaction_mode,
            usage: totals, context: context | null, asks: [ask],
            activated: [string]}
ask      = {ask_id: string, call_id: string, execution_id?: id,
            parent_execution_id?: id, tool: string, request: object}
turn     = {id: string, partial: message | null, elapsed_ms: int, suspended?: bool}
queue    = {steers: int, follow_ups: int, running: int, held: int, waiting: int}
totals   = {input: int, output: int, cache_read: int, cache_write: int,
            cost: number | null, unknown: bool, list: bool}
context  = {tokens: int | null, window: int | null, model: string | null, bytes: int}

event = {type: event_type, session_id: string, instance_id: string,
         turn_id: string | null, seq: int, data: data}
event_type = "turn_start" | "turn_suspended" | "message_start" | "message_update" | "message_end"
           | "tool_execution_update" | "tool_execution_end" | "turn_end"
           | "queue_update" | "queue_dropped"
           | "model_change" | "resume_id" | "steer_unconfirmed" | "compaction"
           | "notice" | "ask" | "ask_end" | "tools_change"
data.turn_start         = {origin?: "provider" | "compaction"}
data.turn_suspended     = {reason: "tool" | "ask", count: int, calls: [suspended_call]}
suspended_call          = {call_id: string, tool: string, execution_id: id,
                           kind: "tool" | "ask", ask_id?: string, expires_at?: int}
data.message_start      = {message: message}
data.message_update     = {text_delta: string} | {thinking_delta: string}
                        | {tool_call: tool_call}
data.message_end        = {message: message, error?: {kind: "aborted"}
                                                    | {kind: "failed", text: string}}
data.tool_execution_update = {call_id: string, tool: string,
                              execution_id?: id, parent_execution_id?: id,
                              parent_call_id?: string,
                              text?: string, ui_blocks?: [ui_block]}
data.tool_execution_end = {message: message}
data.turn_end           = {outcome: "done" | "aborted"} | {outcome: "error", error: string}
data.queue_update       = queue
data.queue_dropped      = {messages: [message]}
data.model_change       = {model: string}
data.resume_id          = {provider: string, resume_id: string, lost: bool, cut: int}
data.steer_unconfirmed  = {message: message}
data.compaction         = {trigger: "manual" | "auto", tokens_before: int | null,
                           tokens_after: int | null}
data.notice             = {text: string}
data.ask                = ask
data.ask_end            = {ask_id: string, outcome: "answered" | "ended"}
data.tools_change       = {activated: [string]}

message = {id: string, role: "user" | "assistant" | "tool_result",
           content: [block], origin?: origin, model?: string,
           stop_reason?: stop_reason, tool_call_id?: string, tool_name?: string,
           execution_id?: id, is_error?: bool, usage?: usage, ui_blocks?: [ui_block]}
block     = user_block | {type: "thinking", thinking: string} | tool_call
user_block = {type: "text", text: string}
           | {type: "data", content_type?: string, data: json,
              id?: string, revision?: string}
           | {type: "image", content_type: string, data: string, size?: int,
              id?: string, revision?: string, alt?: string}
           | {type: "file_ref", id: string, content_type: string, size?: int,
              revision?: string, name?: string}
tool_call = {type: "tool_call", id: string, name: string, arguments: object}
origin    = {kind: "user" | "background" | "product" | "hook",
             id: string | null}
stop_reason = "end_turn" | "tool_use" | "max_tokens" | "refused" | "aborted" | "error"
usage = {input: int, output: int, cache_read: int, cache_write: int,
         cost?: number, cost_kind?: "list" | "billed",
         context_tokens?: int, context_window?: int}
# the envelope of a UI block; each other key is a field of its kind
ui_block = {kind: name, text: string, cut?: bool, *: json}

# order rules (a schema cannot show them; a change needs a new protocol number)
O1 challenge is the first server frame, once; hello is the first client
   frame; the server sends nothing but challenge before hello and nothing but
   welcome or refused after it, and the client sends nothing else before
   welcome. proof = base64(HMAC-SHA256(SHA-256(token), the 32 bytes of nonce)).
O2 each req gets exactly one res, also at timeout; none after the close.
O3 per subscription: the subscribe res, which carries the replayed events,
   then its live events in seq order with no gap and no duplicate after the
   replay, then at most one session_end, last. No frame of a sub follows its unsubscribe res.
O4 session_end comes after every event of the session.
O5 frames of two subscriptions, and a res and an event, have no order
   between them.
O6 the records.subscribe res comes before every record, records, and
   records_end frame of the connection; no such frame comes after the
   records.unsubscribe res, and records_end is the last frame of the feed.
```
<!-- wire-schema:end -->

### Content block limits

`prompt`, `steer`, and `follow_up` accept `"text"`, `"content"` (a non-empty list of `user_block` items), or both, subject to these bounds:

- **Per message:** at most 32 blocks; combined user payload (`text` + encoded `data` + base64 `image` + metadata) at most 4 MiB (`4_194_304` bytes).
- **`data`:** at most 64 KiB JSON-encoded per block, 128 KiB total per message, max JSON nesting depth 64. Use strings for large IDs and revisions so JavaScript clients preserve them losslessly.
- **`image`:** `image/png`, `image/jpeg`, `image/webp`, or `image/gif` only (decoded bytes must match the declared raster header); at most 1 MiB decoded per image, 4 images and 2 MiB decoded total per message.
- **`file_ref`:** metadata (`id`, `content_type`, `revision`, `name`) at most 256 bytes each; `alt` on `image` at most 512 bytes; URIs containing userinfo, sensitive query/fragment credentials, or malformed URI syntax are rejected.
- **`tool_execution_update`:** ephemeral and coalesced per running tool call (never persisted or sent to the model); carries non-empty `call_id` and `tool`, optional `parent_call_id` (for nested calls), optional replaceable `text` (valid UTF-8 tail of 1 to 16,384 bytes), and optional replaceable `ui_blocks` (1 to 8 validated `ui_block` objects). At least one of `text` or `ui_blocks` is present.

### Optional extensions

Optional product and server capabilities live outside the hashed core schema above, so adding or evolving an extension operation does not change `schema_sha256` or bump the global protocol number. When a server enables named `Helyx.Transport.WebSocket.Extension` modules (those implementing `id/0`) or optional server capabilities (`push`), `welcome` advertises their sorted names in `extensions` (omitted when none are enabled).

Rules for `welcome.extensions` and extension evolution:

- **Bounds and shape:** `welcome.extensions` holds at most 64 `name` items (the server reserves 1 slot for built-in `push`, allowing up to 63 named `WebSocket.Extension` modules). Clients treat an absent or `null` key as empty, tolerate duplicate names, and treat a non-array, more than 64 items, or any invalid `name` as a contract break.
- **Additive evolution:** Because advertised extension names carry no per-extension version and are not covered by `schema_sha256`, changes to an advertised extension must be additive (new optional fields, new extension error codes matching `ext_error_code` on custom ops, or new op names). An incompatible change to an existing op's params or result requires a new op name or a new extension `id/0`.
- **Extension error codes:** Both custom ops (`Operation::custom`) and optional built-in extension ops may return any `ext_error_code` (1 to 64 printable non-space ASCII bytes without `:`); clients degrade malformed strings to `"failed"` rather than dropping the connection.

```text
# coding extension (`CodingAgent.WireOps`, advertised as "coding")
params.start (extra)        = {worktree?: {branch: string, base?: string,
                                           start_from_origin?: bool}}
result.start (extra)        = {worktree?: {path: string, branch: string}}
params.worktrees.list       = {cwd: string}
params.worktrees.remove     = {path: string, force?: bool}
params.git.diff             = {cwd: string, scope?: "uncommitted" | "branch", base?: string}
params.git.commit           = {cwd: string, message: string, paths?: [string]}
params.git.push             = {cwd: string}
# from and to: a turn id of the session, or its ref refs/helyx/checkpoints/<session>/<turn_id>
params.checkpoints.list     = {session: string}
params.checkpoints.diff     = {session: string, from: string, to?: string}
params.checkpoints.restore  = {session: string, turn_id: string}

result.worktrees.list       = {worktrees: [worktree]}
result.worktrees.remove     = {}
result.git.diff             = {diff: string, truncated: bool, files: [git_file]}
result.git.commit           = {sha: string}
result.git.push             = {output: string}
result.checkpoints.list     = {checkpoints: [checkpoint]}
result.checkpoints.diff     = {diff: string, truncated: bool}
result.checkpoints.restore  = {restored: true, turn_id: string}

worktree      = {path: string, branch: string | null, head: string | null, dirty: int,
                 ahead: int | null, behind: int | null}
git_file      = {path: string, status: "added" | "modified" | "deleted" | "untracked",
                 added: int | null, removed: int | null}
# created_at in POSIX milliseconds
checkpoint    = {turn_id: string, ref: string, sha: string, created_at: int}

# push capability (advertised as "push" when :push is configured)
# push alerts include data.server (SPKI pin) and deep-link ?server=<pin> when :server_id is set
params.push.register        = {device_id: string, token: string,
                               platform?: "ios" | "android" | "web"}
params.push.unregister      = {device_id: string}
result.push.register, result.push.unregister = {}

# changes extension (`Helyx.Changes.Extension`, advertised as "changes")
# wait_ms: 1..50_000
params.changes.wait         = {after?: {boot: string, revs: {string: int}},
                               wait_ms?: int}
result.changes.wait         = {boot: string, revs: {string: int}, changed: bool}

# declarative UI & Web Surface extension (`Helyx.UI.Extension`, advertised as "ui")
params.ui.screens           = {}
result.ui.screens           = {version: 1, title: string, workspace: "canvas" | "threads",
                               chat: bool, screens: [object], errors: [object]}
params.ui.render            = {screen: string, params?: object}
result.ui.render            = {version: 1, screen: string, topics: [string], tree: object}
params.ui.action            = {screen: string, action: string, params?: object,
                               request_id?: string}
result.ui.action            = {version: 1, status: "ok", toast?: string, close_sheet?: bool,
                               refresh?: bool, navigate?: {screen: string, params?: object},
                               data?: object}
                            | {version: 1, status: "invalid", message?: string,
                               errors: {string: string}}
                            | {version: 1, status: "conflict", message: string,
                               errors?: {string: string}}
params.ui.surface           = {screen: string, have?: string}
result.ui.surface           = {version: 1, screen: string, rev: string, unchanged: bool,
                               js?: string, css?: string, ops: [string], topics: [string],
                               error?: string}
# ui.surface_invoke enforces Authority ∩ screen.ops, target op deadline/slot,
# max 4 concurrent calls per connection, and params <= 512 KiB (2,048 keys/items, depth 16)
params.ui.surface_invoke    = {screen: string, op: string, params?: object}
result.ui.surface_invoke    = object

# product_db extension (`Helyx.ProductDB.Extension`, advertised as "product_db")
# params: up to 128 scalar SQL binds; max_rows: 1..500
params.data.query           = {sql?: string, params?: [string | number | bool | null],
                               max_rows?: int}
result.data.query           = {columns: [string], rows: [[json]], truncated: bool}
```
