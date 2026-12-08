# The client contract

> **Status: Partially superseded by [ADR 0008](0008-client-server-wire.md) and [ADR 0016](0016-simplification-reset.md) (§4).** Data-only contract values, snapshot + event rendering, and the closed operation model still hold; local-only/HTTP+SSE transport choices were replaced by the WebSocket wire (ADR 0008), and native clients now share a lean Rust core (`clients/rust/core` + `net` + `ffi`) with `u64` sequence numbers and `serde_json::Value` (ADR 0016 §4).

A client shows a session and sends operations to it: the TUI now, and a SwiftUI app for macOS and iOS later. The server owns all session state, and a client only renders it (README). This ADR defines the contract between a client and a session. Every client uses the same operations, snapshot, and events, through different transports: function calls and OTP messages in one node, or a Transport plugin across devices.

The research is in `docs/research/agent-client-protocols.md`, `docs/research/agent-ui-protocols.md`, and `docs/research/swiftui-client.md` (2026-09-26).

## Decision

### 1. Helyx owns the contract

Helyx chooses its event names, shapes, and rules to meet its own needs. External protocols are references, not rules. Compatibility with an external protocol is the job of a Transport plugin, never of core. An event change states the concrete problem that it solves.

### 2. The contract is a closed list

The contract is the operations below, the snapshot, the events, and the end signal. Nothing else in `Helyx.Session` or `Helyx.Core` is part of it.

| Operation | Reply |
|---|---|
| `start(opts)`, `resume(opts)` | a session, or a start error (below) |
| `subscribe(session)` | `{:ok, snapshot, ref}`, or `{:error, :session_not_found}` |
| `prompt`, `steer`, `follow_up` (text, and an optional product origin) | `:ok`, or an error atom |
| `abort` | `:ok` |
| `set_model` (a `provider/model` string) | `:ok`, or a model error |

- **Every value is data:** strings, numbers, booleans, atoms, lists, maps, and structs of these. No pid, reference, function, or module. The one exception is the `ref` of `subscribe` in the local transport (below). A remote transport does not send it.
- **Start errors for a client:** `:invalid_cwd`, the model errors (`{:invalid_model_ref, ref}`, `{:unknown_provider, id}`), and, for `resume`, `:not_found` when the directory has no saved session. Any other start error reaches a client as `{:start_failed, text}`, where the text is for a person. The product still gets the full term, and so does the log. This map is not built yet: it belongs to a transport, and none exists.
- **Turn errors:** the `error` of a failed turn, in `turn_end` and `message_end`, is text for a person that Core writes, at most 4000 bytes. The log gets the reason with more detail, built to about the line size of the Logger formatter, so the log line does not grow with the size of the reason. Core makes the reasons that hold pids and refs (a bad return or a bad action of a provider, a provider process that ends), so Core turns them into text in one place, and the rule "every value is data" is checked there. Every client shows the same words, and a transport has nothing to encode (revision of 2026-10-12).
- **A missing or ended session:** `subscribe` to a session that is not running returns `{:error, :session_not_found}`. It does not exit, and it leaves no subscriber entry and no monitor. An operation on such a session returns the same error.
- **A call that times out:** an operation whose call passes its timeout exits in the caller. This is also true when the session stopped with the reason `:timeout` during the call: the exit is the same, and the session does not check which case it is (revision of 2026-10-16).
- **The end signal:** a subscriber learns that a session ended from one signal with a reason as data. The local transport gives it as the `:DOWN` of the caller's monitor of the session process, whose `ref` `subscribe` returns: `{:DOWN, ref, :process, pid, reason}`. `Session.end_reason/1` maps `reason` to `:stopped` or `:crashed` (`docs/features/end-signal.md`). The caller owns the ref and demonitors it when it no longer wants it. The `pid` is not a contract value. A remote transport sends the end signal as a last event and then closes the stream. A stream that closes with no end signal is a lost connection, and the client subscribes again.
- **Not in the contract:** `Session.pid/1`, `Core.plugins/2`, and the registry and supervisor names. They are for the product and for a Transport plugin inside the node. The TUI stops using `Session.pid/1`.

### 3. A client joins with a snapshot

`subscribe` returns a snapshot valid at a `seq`, and then delivers the events after that `seq` (`docs/features/session-snapshot.md`, #163).

- **The rule:** the transcript cells from a snapshot at `seq` equal the transcript cells folded from every event up to `seq`, and so do the model, the queue counts, the streaming message, and the run state. The rule does not cover what is not in the transcript: notices ("aborted", "error: …", harness notices, "resumed session"). A late client does not show them. A session that does not save is the exception (revisions of 2026-10-15 and 2026-10-16): the snapshot carries `persisting`, and a late client shows the not-saved text when it is false. Since #385, a partial reply with a tool call joins the transcript, with an `aborted` result for each call, and since #432 a partial reply with text only joins too, with the stop reason `aborted` or `error`, so the rule covers both. To rebuild them, the session would have to store display state that the model never reads.
- **Session instance:** each start of a session process, a resume too, is a new instance with a new `instance_id`, and every event and snapshot carry it. A resume keeps the session id and starts `seq` at 0 again, and two Cores can hold one session id. So a client first drops every event whose `instance_id` is not the one of its snapshot, and then every event with a `seq` at or below the snapshot's `seq` (#204, `docs/features/session-instance.md`). Since the revision of 2026-10-03, this rule is for a client that reconnects; the TUI subscribes once and does not apply it.
- **Reconnect:** a client that loses its connection subscribes again and gets a new snapshot. The new snapshot replaces all the session state that the client holds: the client drops its old cells and sets its last `seq` to the `seq` of the new snapshot. It then applies only events of the instance of the new snapshot with a higher `seq`. Notices that the client showed before the reconnect are gone, as for any late client, but for the not-saved state, which the new snapshot carries as `persisting` (revision of 2026-10-16). A server buffer that replays events after a `seq` is an optimization for later.

### 4. Operations and lost replies

- **Three kinds of command.** Client actions (quit, scroll, copy, theme) stay in the client. Session operations are the operations of section 2; each client shows them in its own way, for example `/model` in the TUI and a picker in an app. Server commands, when the first one is needed, are prompt templates: data with a name, a description, an argument hint, and a template. They add no extension interface.
- **A lost reply.** A client never sends an operation again on its own. When the reply of an operation is lost, the client shows the result as unknown and subscribes again. The new snapshot can show that the operation took effect, but it cannot always show that it did not: for example, two steers with the same text look the same. So the result can stay unknown after the reconnect, and the user decides whether to send it again. Request ids with a bounded duplicate check come later, when a client needs to retry on its own.

### 5. Compatibility

Replaced by the revision of 2026-10-03 (Revision, below).

### 6. Transports

- The local transport (function calls and OTP messages in one node) is the only transport now.
- The first remote transport is HTTP with Server-Sent Events, as a Transport plugin. Its routes, formats, bounds, and security are in its own feature doc.
- ACP support is a later Transport plugin. It maps the JSON-RPC transport, the session lifecycle, replay, commands, and the Helyx behavior that ACP does not have. Core gives it data values, the snapshot, and `seq`.

## Considered options

- **ACP as the native contract, or the ACP v2 event model in core.** Rejected. ACP v2 is a draft, so core stability would depend on an external draft. An ACP plugin must map the lifecycle, replay, and commands in any case, so the gain is small. Core stays small (AGENTS.md), and a transport is a plugin.
- **Stable ids for messages and tool calls now.** Deferred. They would remove the position rule for provider tool ids that repeat. They did not remove the former accepted limit of section 3; consistent cell-creation rules did (revision of 2026-10-02). Reconnect does not need ids, because each reconnect takes a full snapshot. They come when the second-client test, or a client, shows a need.
- **Store notices and failed partial replies with text only, so that a snapshot can rebuild them.** Rejected for notices: this is display state that the model never reads. Revised for partial replies by #432: such a reply joins the transcript, and the model reads it.
- **Request ids with duplicate detection in the first version.** Rejected for now: no client retries on its own.
- **Phoenix Channels as the first remote transport.** Rejected for the first transport: the Swift clients for the Channels protocol are weak. HTTP with SSE needs no special client library. Phoenix can still come later in a Transport plugin (AGENTS.md); it never goes into core.
- **LiveView Native.** Rejected: the library is archived.

## Consequences

- A contract value that holds a pid, a reference, a function, or a module is a defect. The TUI uses only the contract, so a remote client can do all that the TUI does.
- The rule sentence of `docs/features/session-snapshot.md` changes to state its exclusions, as in section 3. This goes in with this ADR.
- New tickets, in this order:
  1. `subscribe` and the operations return `{:error, :session_not_found}` for a missing or ended session. The start errors for a client follow section 2. The TUI drops its alive check before the subscribe.
  2. The end signal. The TUI stops using `Session.pid/1`.
  3. A second-client test with the local transport. A second subscriber joins during streaming, disconnects, subscribes again, and sends a steer. The test covers a turn that succeeds, a turn that fails, and an abort, and it checks the rule of section 3 at each join. An unstarted call that gets an `aborted` result shows one closed cell in the joined client and in the live client (revision of 2026-10-02). At the reconnect, it checks that the client's `seq` is the `seq` of the new snapshot and that no event at or below it changes the view. Since the revision of 2026-10-03 the TUI view model has no `seq`, so the test no longer checks this; the check comes with the first client that reconnects.
- The HTTP and SSE Transport plugin, a SwiftUI spike, typed blocks, and ACP support wait until the second-client test passes. Each gets its own feature doc or ticket.

## Revision

2026-10-02, ticket #305 (owner decision). The accepted limit of section 3 is removed. A call that never started and got a result in the transcript, such as an `aborted` one, shows a closed cell in the live client and in a late client. The live fold and `ViewModel.from_snapshot/1` make a tool cell with one function, and a result with no open cell gives a closed cell to its call in the last assistant message. The snapshot keeps its bulk construction. The revision of 2026-10-03 replaces this last sentence and the TUI cell rules of this revision: the TUI makes its cells from the messages, and `ViewModel.from_snapshot/1` folds the snapshot messages through the live fold.

2026-10-03, ticket #404 (owner decision). The tickets after #404 build it.

- **Section 5 is replaced.** A client works with one Helyx version: at connect it compares the version for equality and refuses a mismatch. A client in the same node as its Core needs no check. The remote check is built with the first remote client, not now. It compares a build id, because two dev builds can share a version. It has no hand-bumped version number.
- **Tolerant reader.** Within its version, a client dispatches on the event type first. Each known type has a clause that matches the type only and checks its payload inside, so a known event with a broken shape is a contract break, and the client does not repair it. Only a type that no clause names is ignored. An unknown field is ignored. An unknown block kind shows a placeholder, such as `[unsupported block: image]`. Block kinds and roles dispatch the same way.
- **The TUI drops the instance and `seq` guards of section 3.** The TUI subscribes once. The registration and the snapshot happen in one server handler (the subscribe clause of `lib/helyx/session/server.ex`), so no event of another instance or of an older `seq` can reach it. The TUI exits when the session ends. Section 3 stays for a client that reconnects.
- **TUI cells from the messages.** Each call of the streaming message and each call with no result shows an open cell labelled "awaiting result". The message proves that the call exists, not that it runs: an API provider runs it after `message_end`, and a harness program already runs it. A call that later gets an `aborted` result shows the label until that result. A result closes its cell. The TUI does not read `tool_execution_start`, and since #433 Core does not emit it. `ViewModel.from_snapshot/1` folds the snapshot messages through the live fold, so the live and snapshot paths of the TUI share one pairing rule. Core and the TUI can still disagree, so the tests that compare a client against real session events stay. `Snapshot.turn.running` is removed from Core.
- **Cost.** A native app and its server must update together: an app that is older than its server refuses to connect until it updates.

2026-10-04, ticket #433. Fewer turn events. `turn_start` goes out once per turn. `turn_end` goes out on every end path with an `outcome` (`:done`, `:aborted`, or `:error` with the reason) and no message: `message_end` carries the message. `agent_start`, `agent_end`, and `tool_execution_start` are removed. `Helyx.Event` lists the events. Under section 5 as replaced, the change costs one release and no compatibility code.

2026-10-12, ticket #509 (owner decision, `docs/reviews/2026-10-12-domain-review.md`, A2 and Q1). Section 2 gets the bullet "Turn errors": Core writes the error text of a failed turn, and the `error` field of its `turn_end` and `message_end` is a string. The `message_end` of an aborted turn keeps `error: :aborted`. Before, a client got the reason as a term, with pids and refs, and the TUI made its own text from it. The start-error map of section 2 still belongs to a transport. An error code field waits until a client acts on the kind of error.

2026-10-15, ticket #606 (owner decision). `Helyx.Session.Snapshot` gets `lock_lost`, a boolean: true after the session lost the writer lock that it held, false while it holds it and for a session with no file. A loss before the first subscribe sent its notice to no client; now a client shows the notice text when its snapshot has `lock_lost: true`. So section 3 gets one exception to "a late client does not show notices". The notice event stays. A client is a tolerant reader, so the new field is compatible (`docs/features/session-lock.md`, decision 5).

2026-10-16, tickets #629 and #637 (joint review of 2026-10-16). `lock_lost` is removed from `Helyx.Session.Snapshot`. The snapshot gets `persisting`, which the session derives on read: true while the session appends to its file. It is false for a session with no file and after a write failure. So a late client also learns of a write failure. A client shows `Helyx.Reason.text(:not_saved)`, which is true in every case. Section 2 gets the bullet "A call that times out": a session that stopped with the reason `:timeout` during a call gives the exit of a timeout, not `{:error, :session_not_found}`. The session API no longer checks after a timeout whether the process still lives.

2026-10-16, ticket #637. The tolerant reader of the TUI keeps two tolerances: it ignores an event type that no clause names, and it shows a placeholder for a block kind that it does not render. A message of a role that it does not know, and a `message_update` with no delta key that it knows, are contract breaks: the TUI crashes. "Roles dispatch the same way" in the revision of 2026-10-03 no longer applies to the TUI. A client works with one Helyx version (section 5 as replaced), so a new role or delta kind comes with a client update.

2026-10-17, ticket #649 (owner decision). The option "Stable ids for messages and tool calls now" is taken for messages: every message has an id, and every user message has an origin (`docs/features/message-identity.md`). A client that stores the conversation needs them, to store each message once across a restart and to tell what the user wrote from what Core or a product injected. Core makes the id when a message opens, so `message_start` carries it, and keeps it through `message_end`, `tool_execution_end`, the transcript, the snapshot, and the session file, whose entry id is the message id. The interrupted results of a resume get an id derived from their assistant message and the place of the call. The origin kinds are `:user`, `:background`, and `:product`, and `:unknown` on read for a file from before the change; product code sets `:product` with an option of `prompt`, `steer`, and `follow_up`. `queue_dropped` and `steer_unconfirmed` carry the user messages beside their texts. Tool call ids stay provider wire ids, and the position rule for provider tool ids that repeat stays. The fields are additive, so a tolerant reader needs no change. Request ids for operations stay deferred (section 4): an origin id in a snapshot shows that a prompt was admitted, but its absence does not show that it was not.

2026-10-17, ticket #656 (owner decisions, ADR 0008). One long-running server owns the sessions, and every client uses one wire contract (`docs/features/wire-protocol.md`). This revision replaces the parts of four sections:

- **Section 2.** The closed list gets the end of a subscription by its credits, with the fixed reason `:slow`: past 16,384 unacked events, the session ends the subscription and never waits (#659). The start-error map is built by the wire, with its error codes. On the wire, the end signal is one `session_end` frame after every event of the session; it ends that subscription, and the connection stays open.
- **Section 3.** The rule now reads: a snapshot equals the loaded suffix of the transcript plus the full current state (the turn partial, the model, the queue counts, `persisting`, `seq`, the usage totals, and the context-usage state). A wire subscribe gets a tail snapshot; older messages come in pages, which change neither the totals nor the cursor. The notice exclusions stay. A client that reconnects subscribes with the `instance_id` and `seq` of the last event it applied and gets the events after it from a replay ring of the session; a new snapshot comes only when the ring cannot serve them. "A server buffer that replays events after a `seq` is an optimization for later" no longer applies.
- **Section 5 (as replaced on 2026-10-03).** A client compares one protocol number for equality at connect, not a build id. A test of the schema fails a wire change without a new number.
- **Elsewhere.** "A Transport plugin" in the introduction and in sections 1 and 2 now reads: a transport module, which uses only the public session and server API. The names that section 2 lists as not in the contract are for the product only. The TUI keeps the drop of the instance and `seq` guards (revision of 2026-10-03) while it subscribes in the node; with #662 it attaches over the wire, reconnects with `after`, and keeps the `seq` of the last event it applied.
- **Section 6.** The first remote transport is WebSocket with JSON frames, which can also run over stdio, not HTTP with Server-Sent Events. It is a bundled module, `Helyx.Transport.WebSocket`, not a Transport plugin: Core has no Transport interface. ACP support, if it comes, is such a module too. The consequence "the HTTP and SSE Transport plugin" now reads: the WebSocket transport (#660).

2026-10-19, ticket #756 (orchestrator decision, owner away). The log holds no message text. Section 2, "Turn errors": the log gets the kind of the reason only, `turn failed: <kind>`, not the reason with more detail; the text stays in `turn_end` for the client. A crash report of a session process shows no state, no last message, and no argument of a stack frame (`docs/features/session-lifecycle.md`, "Log and crash reports").
