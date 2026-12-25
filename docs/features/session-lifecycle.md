# Session lifecycle

## Goal

The Core turn contract: how a session starts, runs, and ends a turn with its provider process, and the wait before the next turn. The provider protocol (requests, actions, replies) is in `docs/features/one-provider-path.md`. The harness programs are in `docs/features/long-lived-harness.md`.

## Owners

- `Helyx.Session.Server.TurnLoop` owns the lifecycle. It matches each input (a client call or a message) to the current phase: `%Helyx.Session.Server.Flow.Idle{}`, a turn phase (`Preparing`, `Sending`, or `Live`), or `%Helyx.Session.Server.Flow.Waiting{}`. A lifecycle message of a turn, a wait, or a provider process that is no longer current is dropped there. Any other message crashes the session. `Helyx.Session.Server` drops a stream event or a tool result of a turn that is not current. A tool request of a turn that is not current gets the answer `aborted`.
- `Helyx.Session.Server.Wait` owns the turn end (`Wait.finish/2`) and the wait after it.
- `Helyx.Session.Server.Records` is the only writer of the transcript and the SQLite session store (`Helyx.Store`). `Records.finish/2` closes the records of a turn.
- `Helyx.Session.Server.Steering` is the only writer of the steer state (`Helyx.Session.Queue`).
- `Helyx.Session.Server.Events` is the only writer of `seq` and the subscribers.
- The provider process (`Helyx.Session.ProviderProcess`) is a Task of the hands. `init/3`, `request/3`, and `info/2` run only there. Core calls `id/0` when it registers the plugin, and the hands run `release/3` in their own Tasks under the release deadline. The provider process keeps no turn state.

## Phases

`State.phase` is one value, and each phase holds only the provider states it can have
(`Helyx.Session.Server.Flow`):

| phase | provider | meaning |
|---|---|---|
| `Flow.Idle` | gone, connecting, or up | no turn and no wait |
| `Flow.Preparing` | connecting, up, or `:none` | a turn before its `{:turn, ...}`; the context builds |
| `Flow.Sending` | up | the send of `{:turn, ...}` or `{:compact, ...}` to its answer |
| `Flow.Live` | up | the `:ok` answer to the turn end |
| `Flow.Waiting` | gone, connecting, up, or dying | the wait after a turn |

A turn phase is `Preparing`, `Sending`, or `Live`; the variant is the phase. `Sending` and
`Live` hold the `pending` ref of an open request. `Preparing` is the only turn phase that
admits `:none`: no provider is asked yet at the turn open.

## Turn states

A turn's phase is its Flow variant (`Preparing`, `Sending`, `Live`), not a field of `Turn`. The
line between `Preparing` and `Sending` is the send of `{:turn, ...}`, not its answer. A context
request (`{:need_context, turn_id}`) of a `Live` turn runs a prepare Task (`Turn.prepare`) until
the session answers it, and stays open until the provider replies to that `{:context, ...}`
request (`Live.pending`). The phase stays `Live`, so a steer goes to the provider process.

| Phase | From | To | A steer |
| --- | --- | --- | --- |
| `Preparing` | the turn starts: `turn_start`, the connect, and the prepare Task | `Sending`, when the provider process is ready and the context is prepared | stays in the local queue. At the send it joins the transcript and the end of the context as a user message: it is part of the prompt |
| `Sending` | `{:turn, ...}` or `{:compact, ...}` sent | `Live` at the answer `:ok` | stays in the local queue. At `:ok` the session sends the local steers, in order |
| `Live` | the answer `:ok` | the end of the turn | goes to the provider process with a new `steer_id` |

- A turn that the provider starts by itself (`{:event, id, :turn_start}`) opens a `Live` turn with no user message, and `turn_start` has `%{origin: :provider}`. It opens only with no turn, no wait, and a ready provider process. At any other time the session drops it and its events.
- A failed prepare Task in `Preparing` fails the turn. A failed context build of a context request in `Live` goes to the provider as `{:error, reason}` (`docs/features/one-provider-path.md`, C3).
- With `Helyx.Provider.Loop`, an assistant message with no tool calls ends the turn, unless the loop holds a steer (`docs/features/one-provider-path.md`).
- An answer other than `:ok` to `{:turn, ...}` stops the provider process (`ProviderRequest.stop_after/2`). Its `provider_down` fails the turn. The same holds for `{:compact, ...}`, except `:unsupported`, which runs the summary path of the Compaction plugin. That path ends the turn `done`, with a notice when no summary is made, or `error` when the plugin returns an error or the summary fails (`docs/features/harness-compaction.md`, `docs/features/summary-compaction.md`).

## Message close

The session owns the boundary of the assistant message. It closes the open message at a `message_end` event, at the first `tool_result` of one of its calls (stop `:tool_use`, usage `%{}`), at a taken steer, and at the turn end. A Helyx tool request does not close it: more calls of the same message can still arrive. A result for no open call is dropped.

## Turn end

Every end of a turn runs one path, `Wait.finish/2`, with an outcome: `{:done, stop_reason, usage}` (the terminal of the provider), `:aborted` (`Session.abort/1`), or `{:error, reason}` (a failure). In order:

1. The session kills the prepare Task of the turn, if one runs. The asks of the turn end, and its summary call stops.
2. `Records.finish/2` closes the records.
   - At `done` an assistant message always joins with the provider's stop reason and usage: the open one, or an empty one when none is open.
   - At an abort or a failure, an open message with a tool call joins with the stop reason `:tool_use` and usage `%{}`. An open message with text only joins with the stop reason `:aborted` or `:error`, and its `message_end` has `:aborted` or the error text in `error`. An open message with no block gets its `message_end` and is not stored.
   - Then each open tool call (`Transcript.open_calls/1`) gets an `aborted` error result. No message goes between a call and its result.
3. The steers end (`Steering.end_turn/3`). At `done` a steer with no answer stays in the ledger with the id of its turn, and its late answer alone decides what happens to it. An abort or a failure empties both queues (`Queue.abort/1`, the one owner of this rule): a steer with no answer gets its notice, and one `queue_dropped` event gives the queued texts back to the client, steers first, before `turn_end`. The background ends stay, and hold: they wake no turn until the next turn that is not a compaction opens (`docs/features/background-bash.md`).
4. Each open Helyx tool request of the turn gets `aborted` (`ToolRuns.end_turn/2`), while the provider process lives. No answer is awaited.
5. `turn_end` goes out, here or, while a Helyx tool call of the turn runs, after step 6, with `%{outcome: :done}`, `%{outcome: :aborted}`, or `%{outcome: :error, error: text}`, where `text` is the bounded valid UTF-8 error text (at most 4,000 bytes) produced by `Helyx.Reason.text/1` (ADR 0006 §2). `Helyx.Reason.text/1` passes binary reasons through (up to the byte cut), maps `:not_saved` to `"new messages of this session are not saved"`, unwraps `{error, stacktrace}` crashes and exceptions (bare, under an atom tag such as `:provider_stop` or `:provider_init`, inside `{:provider_error, kind, reason}`, or in a call exit `{reason, {m, f, args}}`) to `Exception.message/1` without raw stacktraces, and falls back to bounded `inspect/2` (`limit: 50`, `printable_limit: 4000`). Bundled providers wrap user-facing program/API error text in `Helyx.ProviderError` (`<id>: <text>`), and every client renders `turn_end`'s `error` text directly (`the turn failed: <text>` in print mode, `error: <text>` in TUI). The log records the kind only (`turn failed: <kind>`).
6. The hands get the cleanup request: `Hands.request_revoke/2` at an abort or a failure, which also ends the turn's background runs, and `Hands.request_cancel/2` at `done` when a Helyx tool still runs. They kill the Tasks of the turn and release their handles.
   While a Helyx tool call of the turn runs (`ToolQueue.running` is not empty), `turn_end` of step 5 waits for the answer to this request, and goes out before the notice of a failed cleanup (#595). The hands handle their messages in order, so a start answer of a background run that they took before the request reaches the session first, and the run counts before `turn_end`. A turn with no running call gets `turn_end` at step 5, also at an abort or a failure. The release of the call delays `turn_end` too: the grace of a `bash` process group at an abort, up to the release deadline for a stuck release (`docs/features/tool-resource-release.md`). The run whose start answer came first lives: the call got `aborted`, and the end of the run joins a later turn (`docs/features/background-bash.md`). While `turn_end` waits, the snapshot shows the turn as running with no partial message, and the events of the wait come before it: a `queue_update`, such as the count of a start answer, and the `queue_dropped` of an abort in the wait. Hands that die in the wait, and a stop of the session in it, end the session with no `turn_end`: the client gets the end of the session, as at a stop in a turn.
7. Only an abort of a turn in `Sending` or `Live` sends `{:interrupt, turn_id}`. It goes after the deny of the turn's pending approval requests and the `aborted` answers of step 4, so the provider process gets them first.

## The wait

`Wait` holds the parts that must end before the next turn: `hands` (the cleanup answer) and `reply` (the answer to an interrupt or an idle close). A provider process that ends also holds the wait: it stays in `State.phase.provider` as `%Helyx.Session.Server.Flow.Dying{}` until the hands' `provider_down`. A provider start with no answer of the hands yet holds the wait too: a turn that ends in `Preparing` ends with an abort or a failure, so its cleanup request goes to the hands after the start, and the hands answer in order. So no idle session holds a provider process with no pid. `TurnLoop` ends the wait when no part is left and no provider process is `Dying`. Then the abort callers get `:ok`, a provider process of another model gets `:close`, and the queue starts the next turn (`Queue.drain/1`): a waiting continue of a hook (`docs/features/before-settle.md`), else every queued steer together, or with none the first follow-up. Each follow-up is a turn of its own, and each normal turn end starts one more while the queue holds a text. With no queued text, background ends that do not hold open a turn with no user message of its own; they join it at the send.

- After a turn that ended `done`, not a compaction, the `before_settle` chain of the hook plugins is the last part of the wait: it starts when no other part is left, and the wait lasts until its answer. A continue starts the next turn after a waiting compaction and ahead of the queued steers and follow-ups (`docs/features/before-settle.md`).
- While the wait lasts, the session starts no turn. A prompt and a follow-up queue as follow-ups, and a steer queues as a steer. So a new turn never runs tools beside a Task of the old turn.
- An interrupt answer `:ok` keeps the provider process. Any other answer, or its armed kill, stops it, and the wait lasts until its `provider_down`.
- A failed cleanup gives one `notice` with a fixed text. The abort still replies `:ok`.
- An abort in a wait gives the queued texts back in a `queue_dropped` event with a nil turn id, as the abort of a turn does, and its caller gets `:ok` at the end of the wait. An abort with no turn and no wait replies `:ok` at once.
- A resume id of the session's provider process for the turn that the wait ended is recorded as in a turn, with the turn id of that turn (#518). Both bundled providers send it while they handle `{:turn, ...}`, so after an abort it comes before the answer to the interrupt, in the wait. Only the process in `State.phase.provider` as `%Helyx.Session.Server.Flow.Up{}` records it: the provider process sends its pid with the event. A resume id at any other time, or of another turn, is dropped. `Transcript.resumable/3` still decides at the next start whether the id is reused.

## Deadlines

Every request of the session to the provider process has a kill armed at the OTP timer server (`ProviderRequest.ask/3`). The loop cancels the kill when the provider replies, and sends the reply after the cancel. A blocked callback blocks the cancel too, so a blocked loop is killed at the bound, whatever the session and the hands do. The timer can fire during the cancel, so a reply can still be followed by the kill; the session takes the `:provider_down` as the last word. The OTP timer fires at the bound or later, so a bound is the least wait, not an exact time.

- The connect kill is armed by the hands as the first act of the provider process, and the loop cancels it after `init/3`, before `{:provider_ready, pid}`. The wait for `:start` from the session is inside this bound.
- The prepare Task arms its own kill before any plugin code, and cancels it before it sends the context. Before it arms the kill, it reads the monotonic clock in milliseconds and adds `deadline_ms.prepare`. The sum goes as `:deadline` in the `opts` of `Helyx.ModelContext.build/2` and of `Helyx.Compaction.compact/2`, the same value for both, and the `Helyx.Memory` recall gets what is left of it (#835). It is the form of the deadline of a session call ("Late calls"). The clock rounds down and the kill is armed after the read, so the kill comes at or after `:deadline`: a plugin that returns before it is not killed by the timer, but the steps after it, such as the recall and the reply, need time too.
- The timer can fire during the cancel, so a reply can still be followed by the kill. Then the `provider_down` decides the end, not the reply.

## Steer

The session gives each sent steer a `steer_id` and keeps it in the ledger of `Helyx.Session.Queue` until its `user_message` and its answer. Delivery is at most once.

| Answer to `{:steer, ...}` | Session |
| --- | --- |
| `:ok` | waits for `{:user_message, steer_id}` |
| `:rejected` | queues the steer for the next turn |
| `{:error, _}`, or the armed kill | the steer is unknown. It is never sent again |

- At `{:user_message, steer_id}` the open assistant message closes, each open call gets `aborted`, and the session appends its own text of the steer. An unknown or repeated id is dropped.
- A steer with `:ok` or an unknown answer and no `user_message` at the end of its turn gets a `steer_unconfirmed` event with its text. At `done` a late `:rejected` still queues it; at an abort or a failure it gets the event at once. A background end gets no event: it goes back to the ends (`docs/features/background-bash.md`).

## Provider death

The session monitors its provider process, and the hands send `{:provider_down, pid, reason}` after they release its handles. The two messages have no order between them. `reason` is `:provider_timeout` after an armed kill, the stop reason after an exit with `{:shutdown, reason}`, `{:task_exit, reason}` after any other exit, or `{:error, text}` from `Helyx.Session.Hands.State` when the release left handles unconfirmed.

- The session holds its provider process in one place, `State.phase.provider`. It is `%Helyx.Session.Server.Flow.Connecting{}` until `{:provider_ready, pid}`, then `%Helyx.Session.Server.Flow.Up{}`.
- The start is a request to the hands (`Hands.start_provider/3`), not a call: the hands can be busy with a release, so the session waits for their answer in its loop (#677). Until the answer `{:provider_start, ref, result}`, the `Connecting` provider has the ref in `start` and no pid; the turn stays `Preparing`, and the session takes client calls and an abort. An answer `{:error, text}` fails a turn with `text`; in a wait it only clears the provider. With `{:ok, pid}`, in the turn or in the wait after it, the session monitors the process and sends it `:start`. So a turn that ends before the answer keeps the process, as one that ends after it does (#726). The process is `Connecting` until its `{:provider_ready, pid}`. The next turn of its model takes it; after a model switch it closes (`close_switched/1`). The process waits for `:start` before `init/3`: `{:provider_ready, pid}` comes from the process and the answer from the hands, and two senders have no order. The process of a summary call (`docs/features/summary-compaction.md`) waits for `:start` too, but a call that ended before the answer stops its process at the answer: that process serves only its call.
- The process is `%Helyx.Session.Server.Flow.Dying{}` until its `provider_down`. Four events make it `Dying`: an answer to an interrupt or an idle close that stops it (`Wait.answered/3`), a stop by the session (`TurnLoop.stop_provider/2`), the `:close` of a model switch (`close_switched/1`), and its `:DOWN` outside a sent turn (`monitor_down/1`). In a sent turn, its `:DOWN` and an error answer to `{:turn, ...}` leave it `Up`.
- Only `provider_down` takes the process out of the phase. A `Dying` process holds the wait (`TurnLoop.progress/1`), and `TurnLoop` never reuses it.
- Outside a turn, the `:DOWN` makes the process `Dying` and starts a wait, so the next turn waits for its `provider_down`.
- In a sent turn (`Sending` or `Live`), the `provider_down` fails the turn with `reason`.
- In `Preparing`, the `:DOWN` holds back `{:turn, ...}`. When the process was started by an earlier turn, its `provider_down` makes the turn connect a new one, once, and the queued steers stay for that turn: `Queue.provider_down/2` settles only the steer ledger. A process that this turn started fails the turn.
- At `provider_down` each sent steer with no notice gets `steer_unconfirmed`, except a background end, which goes back to the ends, and the ledger drops every entry of that process.
- Provider output outside the contract (a bad event, a context request outside `Live` or while one is open (`TurnLoop.handle/2`), a message over a bound) stops the provider process with `{:shutdown, reason}` and fails the turn.

## Idle close

With a ready provider process and no turn and no wait, the session arms one idle timer (`provider_ms.idle`). Each arm has a new ref, and a timer message with an old ref, or during a turn or a wait, is dropped. When it fires, the session sends `:idle_close` with the close bound and waits. `:ok` ends the process, and the wait lasts until its `provider_down`. `:busy` keeps it, and the timer is armed again.

## Instance identity, ModelContext, subscribers, and end signal

- **Instance id (`instance_id`, #204):** every start or resume of a session process mints a fresh 12-byte URL-safe Base64 `instance_id` (`Helyx.Session.Id.new/0`) in `Helyx.Session.Server.Open` (not persisted in storage). Every `Helyx.Event` and `Helyx.Session.Snapshot` carries `instance_id`, and `seq` starts at 0 per instance. Reconnecting clients drop any event whose `instance_id` does not match the snapshot's `instance_id`, then drop any event with `seq <= snapshot.seq` (ADR 0006 §3).
- **Per-session `ModelContext` (#854):** `Helyx.ModelContext` is `mode: :multi`; Core registers plugins in order and the first is the default. `Helyx.Session.start/2` and `Helyx.Sessions.start/2` accept `:model_context` (`nil` or a registered `ModelContext` module; invalid values return `{:error, :invalid_model_context}`). Resuming a stopped session gets the Core's default `ModelContext` (not persisted); attaching to a running session keeps its active `ModelContext`. `Helyx.Tool.context/0` exposes `model_context` so `Helyx.Tool.Agent` propagates the parent's `ModelContext` to child sessions. `Helyx.ModelContext` also defines the optional `user_text/2` callback to rewrite user-origin text before validation (`docs/features/skills.md`).
- **Subscribers and end signal (#434):** `Helyx.Session.subscribe/1` monitors the session process first, then subscribes and captures the snapshot atomically, returning `{:ok, snapshot, ref}` or `{:error, :session_not_found}` (cleaning up the monitor and sending `{:unsubscribe, self()}` on failure or timeout). The session keeps one subscription per caller pid and monitors each subscriber to drop it on `:DOWN` (see `docs/features/replay-ring.md` for acks, replay, and the slow-subscriber drop `{:helyx_end, ref, :slow}`). When the session ends, the caller receives `{:DOWN, ref, :process, pid, reason}` after the last event, and `Helyx.Session.end_reason/1` maps it to `:stopped` (`:normal`, `:shutdown`, `{:shutdown, _}`) or `:crashed` (anything else). On the WebSocket wire, the subscription turns `:DOWN` into a `session_end` frame.

## Session stop

`terminate/2` runs `Helyx.Session.Server.Stop.run/1` on the list of `Stop.work/1`, which is private to `Helyx.Session.Server.Stop`. In a turn, the prepare Task is killed, and the provider process ends with the hands. With no turn, the provider process gets `:close`, also when it is `Dying`, with its armed kill. Then the session stops the hands (`Helyx.Session.Hands.stop/3`) and waits for them, and deletes its background folder.

- The stop of the hands kills every Task that still runs, the provider process of a turn and a background run too, and releases their handles with `:cancel`, as an abort does (`docs/features/tool-resource-release.md`, rule 10). Its answer is every handle that a release of the hands left unconfirmed: at a delivery, at an abort, or at this stop.
- The stop report (#752). `Helyx.Sessions.stop/1` returns `:ok` only when every handle of the session was released, and `{:error, {:not_released, handles}}` when a release failed or timed out. `handles` is the list of the handles still held, the terms of the plugins that hold them, or `:unknown` when the stop got no answer of the hands: hands that did not answer within the bound of their stop and were killed, or a session that another end, such as a second stop or a Core stop, stopped first, also during the abort of the stop. `{:error, :session_not_found}` means that no session ran at the call. The stop has no time parameter and no retry: its bounds are those of the row "session stop" in "Bounds". A stop by another path, such as `GenServer.stop/3` or a Core stop, runs the same releases, and its report goes to no caller; the log names the handles.
- A child session of the agent tool counts: its owner stops it with `Helyx.Sessions.stop/1`, and the release of the parent keeps the child held when the report of the child is not `:ok` (`docs/features/agent-tool.md`, "The stop report of the child"). `Helyx.Sessions.stop/1` also takes the pid of a session process, and then acts on that process only.
- The wire op `stop` keeps its answer `{}` after the session ended, also with handles that are not released: the wire does not carry them (`docs/features/wire-protocol.md`).
- A child process that left its process group (for example with `setsid`) can survive any stop; a caller that must be certain runs Helyx in a container or a cgroup.

## Late calls

A client call of `Helyx.Session` with a timeout exits its caller at the timeout, but its message stays in the session's mailbox. A session that is busy past the timeout, in a slow file write for example, takes the message later, when no caller waits (#679).

- `call_pid/3` in `Helyx.Session` is the one path of every session call. A call with a timeout goes as `{:until, deadline_ms, request}`, where `deadline_ms` is the monotonic time in milliseconds at which the caller gives up. A call with `:infinity`, `abort/1` and the `:stop` call of `Helyx.Sessions.stop/1`, has no deadline.
- `Helyx.Session.Server.Calls` takes the request only before its deadline. At or past it, the call does not act and gets no reply: a late `prompt` starts no turn, a late `steer`, `follow_up`, or `compact` queues nothing, a late `set_model` changes nothing, and a late `subscribe` adds no subscriber. No event goes out for it. A subscribe that times out still ends an earlier subscription of its caller: the caller cleans up after the timeout (`Helyx.Session.subscribe/1`). The session logs one `Logger.info` line with the op name, never the text.
- A timeout tells the caller that it does not know the result. A call that the session takes before its deadline acts, and its reply can come after the caller's timeout. A subscriber sees the result in the event stream.
- The deadline is a monotonic time of the caller's node. Every caller of the session API runs in the session's node. The wire transport of ADR 0008 also runs in that node.
- Core does not count the calls that wait in the mailbox. One caller process has at most one call in flight, but a caller that catches the timeout and calls again adds one more call for each call timeout. So the count grows with the time that the session stalls, and each call keeps its text of at most 4 MiB until the session takes it. An `abort/1` has no deadline: it waits until the session takes it, and then it acts. The TUI starts one abort for each Esc. The stall itself is out of scope (#677). The wire bounds its remote callers per connection (#660).

## Log and crash reports

`Helyx.Reason` (`lib/helyx/data/reason.ex`) keeps session log lines concise and bounded without dumping full message text or raw stacktraces:

- `Helyx.Reason.log/2` logs `<label>: <kind>` as a warning, where `<kind>` is the struct module name, atom, first-element kind of a tuple, or `"term"`. Used for failed turns, tool crashes/bad returns, and memory recall/sync failures.
- `Helyx.Reason.log_term/2` logs `<label>: <inspect>` with bounded `inspect` (`limit: 50`, `printable_limit: 160`), used where an operator needs the term (unconfirmed release handles, transport start errors).
- `Helyx.Reason.task/2` wraps plugin tasks (prepare Task, memory recall/sync, tool release, provider process): on unexpected raises, throws (`:nocatch`), or exits (passing `:normal`, `:shutdown`, and `{:shutdown, _}` through silently), it logs `<label>: <kind>` at `:error` and re-raises with the original stacktrace so links and monitors see the real failure.
- **Process labels (`Process.set_label/1`, #1014):** long-lived processes set a `{module, opaque_id}` label at startup, separate from process registration and routing, and never include user text, paths, credentials, or customer data: `{Helyx.Session.Server, session_id}`, `{Helyx.Session.Hands, session_id}` (falling back to `core` when started standalone), `{Helyx.Hub, core}`, `{Helyx.Hub.RecordFeed, core}`, `{Helyx.Hub.Wake, core}`, and `{Helyx.Coordinator.DelegateWatcher, child_id}`. In OTP diagnostic tools (`:observer`, crash reports, or IEx via `:proc_lib.get_label/1`), two live sessions and their linked Hands processes appear with distinct `{module, id}` labels without inspecting process state: e.g. `for {_, pid, _, _} <- DynamicSupervisor.which_children(Helyx.Core.session_supervisor(core)), {:links, links} = Process.info(pid, :links), do: {pid, :proc_lib.get_label(pid), for(l <- links, is_pid(l), match?({Helyx.Session.Hands, _}, :proc_lib.get_label(l)), do: {l, :proc_lib.get_label(l)})}`.

## Bounds

| What | Bound | Over the bound | Owner |
| --- | --- | --- | --- |
| the answer of the hands to a provider start (`Hands.start_provider/3`) | no timer of the session: the hands answer after the messages before the request, and each release of a delivery or a cleanup has the deadline of 20,000 ms (`release_ms`). Each Task of the hands delivers once, and one cleanup at most is open: one Helyx tool Task, 16 background places, the provider process, and a summary process give at most 20 releases, so 400,000 ms | none: the hands' deadlines hold it. The turn stays `Preparing`, the session takes client calls, and an abort makes a wait that holds until the answer | hands |
| connect: provider process start to `{:provider_ready, pid}` | 30,000 ms, armed kill (`connect_ms` in `Helyx.Session.Hands.State`) | the process ends; its `provider_down` fails the turn with `:provider_timeout` | hands |
| prepare Task | 10,000 ms, armed kill (`deadline_ms.prepare` in `Helyx.Session.Server.State`); the plugins read it as `:deadline` | the turn fails with `:context_timeout`, or a context request gets that error; the provider process stays. As for `:provider_timeout`, the session reads any `:killed` exit of the prepare Task as the timeout, so a linked process that brings the Task down with `:killed` gives the same failure | session |
| answer to `{:turn, ...}`, `{:compact, ...}`, `{:steer, ...}`, `{:interrupt, ...}`, `{:tool_result, ...}`, `{:context, ...}` | 2,000 ms, armed kill (`@provider_reply_ms` in `Helyx.Session.Server.State`) | the provider process ends; in a turn its `provider_down` fails the turn with `:provider_timeout`; a kill that fires in the next turn fails that turn | OTP timer server |
| answer to `:close` and `:idle_close` | 5,000 ms, armed kill (`@provider_close_ms` in `Helyx.Session.Server.State`) | the provider process ends | OTP timer server |
| `Live`: the `:ok` answer to the terminal | unbounded, accepted: a model turn has no time bound | the user aborts; the interrupt has its armed kill | client |
| idle time with a ready provider process | 1,800,000 ms (`provider_ms.idle` in `Helyx.Session.Server.State`) | the idle close | session |
| queued steers, and sent steers until their `user_message` and their answer, also after their turn | 32 together (`@limit` in `Helyx.Session.Queue`) | `{:error, :queue_full}` to the client | session |
| queued follow-ups | 32 (`@limit` in `Helyx.Session.Queue`) | `{:error, :queue_full}` to the client | session |
| background ends that wait | 16 with the live runs, in every turn phase: a run keeps its place until a turn takes its end, plus the lost ends of a resume (`docs/features/background-bash.md`, "Bounds", #587) | a start over the 16 places runs nothing | hands, session |
| texts of one `queue_dropped` event | the queued steers and follow-ups: at most 32 and 32, each as the client sent it, so each at most 4 MiB (`Helyx.Session.max_text_bytes/0`). The event holds no text that the queue did not hold | none: the queue limits hold it | session |
| bytes of text, thinking, and tool calls in the open assistant message | 8 MiB (`@max_message_bytes` in `Helyx.Session.Turn`) | `{:message_too_large, bytes, max}`: nothing is added, the provider process stops, the turn fails | session |
| blocks in the open assistant message | 1,024 (`@max_message_blocks` in `Helyx.Session.Turn`) | `{:too_many_blocks, blocks, max}`: as above | session |
| Helyx tool requests of one turn | at most 8 run (`@max_running`), a call of a tool that is not concurrent alone, and at most 16 wait (`@max_waiting`), in `Helyx.Session.ToolQueue` (`docs/features/one-provider-path.md`) | an error result to the provider at once; nothing runs | session |
| encoded bytes of the running and waiting Helyx tool calls | 8 MiB together (`Turn.max_message_bytes/0`, read by `ToolQueue.request/5`) | an error result to the provider at once; nothing runs | session |
| messages that wait in the session mailbox before a provider send | 10,000 (`@max_session_queue` in `Helyx.Session.Stream`) | `{:session_behind, length, 10000}`: the provider process stops, the turn fails | provider process |
| hands release of one cleanup or delivery | 20,000 ms (`release_ms` in `Helyx.Session.Hands.State`) | the handles stay unconfirmed, and the hands refuse tool calls and provider starts until the session stops (`docs/features/tool-resource-release.md`, rule 6); a failed cleanup gives a notice | hands |
| wait of a client call in the session's mailbox | the deadline of its caller: the call timeout of `Helyx.Session`, 5,000 ms (`@call_timeout_ms`); `abort/1` and the `:stop` call have none | the call does not act and gets no reply; one `Logger.info` line with the op name ("Late calls") | session |
| client calls that wait in the mailbox of a stalled session | unbounded, ticket #677: a call with a deadline, one for each caller process and each call timeout of the stall, each with a text of at most 4 MiB; an abort, one for each caller of `abort/1` ("Late calls") | each call stays until the session takes it; then a call past its deadline does not act, and an abort acts | session |
| session stop | closes 5,000 ms, then the hands 22,000 ms (`@hands_stop_ms` in `Helyx.Session.Server.Stop`): the hands handle the messages before the stop call first, such as the end of a closed provider process with its release, and the release of the stop ends by one release deadline (`release_ms`) from the send of the stop call; the shutdown is `Stop.shutdown_ms/0`, 30,000 ms | the hands are killed, and the provider process and the tool Tasks end with them: no release runs, and the stop report is `{:not_released, :unknown}` | session |

## Ownership

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
| --- | --- | --- | --- | --- | --- |
| provider process | the hands (`Hands.start_provider/3`), a Task in `tasks` | hands, linked; the session monitors it | `:close` at the session end when no turn runs, or when no turn and no wait runs and its model is not the session's model (after a model switch; a switch away and back during a turn keeps it), or `:ok` to an idle close; then the hands release its handles | the link ends it with the hands; its end is a `:DOWN` and a `provider_down` | kept after an interrupt `:ok`; any other answer or the armed kill stops it. An abort in `Preparing` sends no interrupt and keeps it, also when its start answer comes after the abort (#726) |
| prepare Task | the session, under the task supervisor | the session, monitored; its ref and pid in `Turn.prepare`, with the messages that it got | sends the context, which the session takes only with the ref of its current Task; when the plugins kept the messages, they go back as `:base`, and the reply holds no copy of the transcript (#728) | its armed kill ends it after an untrappable kill of the session | killed by `Wait.finish/2` at every turn end |
| Helyx tool Task | the hands (`Hands.run/4`) | hands, linked | the result goes to the session | the link | killed and released by the cleanup request |
| background Task, after `Helyx.Tool.started/1` | a Helyx tool Task that took a place | hands, linked, outside every turn | released at its end; the end goes to the session | the link | not ended by an abort; the stop of the hands ends it and releases its handles |
| open request to the provider process | the session (`ProviderRequest.ask/3`) | the provider process, with its armed kill | answered | ends with the provider process | answered, or the kill stops the provider process; a late reply is dropped |

## Out of scope

- The provider protocol: `docs/features/one-provider-path.md`.
- The harness programs: `docs/features/long-lived-harness.md`.

## Current limits

- A cut with no block stores no message. The last stored assistant message is then an older one, so a later turn can resume an older provider session (`Transcript.resumable/3`).
- An abort with a tool call joins the message with the stop reason `:tool_use`, not `:aborted`. So `Transcript.resumable/3` still resumes the provider session, which may not keep that partial message.
- A stop reason that arrives while a steer waits is lost in two cases (#539). `Helyx.Provider.Loop` drops a `done` with no content while a steer is held, before the stream check, so nothing checks its stop reason and no message joins; a `done` after content keeps its stop reason in the `message_end` it sends. `Helyx.Provider.ClaudeCode` holds a `result` that comes while a steer is unresolved, and drops it when the steer starts; the session closes the open answer with `:end_turn`, or `:tool_use` when it has a tool call (`Records.take_steer/2`). In both cases a `:refused` or `:max_tokens` answer before the steer shows no stop line in the TUI. Accepted: the user already sent new input for the turn, so the missing line does not change the next step.
- An armed kill of a request of the old turn (a steer, a tool result, a context) can fire in the next turn and fail it. Only a provider that did not answer within its bound does that.
- A provider process of an earlier turn that ends after the context is prepared, before the session reads its `:DOWN`, ends in `Sending`, and the turn fails.
- At a session stop during a wait for an interrupt or an idle close answer, the armed kill of that request still runs beside the kill of the close. When it fires first, it kills the provider process before the close answers. The release still runs.
