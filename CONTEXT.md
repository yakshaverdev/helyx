# Helyx

Helyx is an Elixir substrate for agent-native, stateful products. This glossary fixes the words used in code, docs, issues, and tests.

## Components

**Core**:
The part of Helyx every product needs: plugin registration, OTP supervision, and interface dispatch.
_Avoid_: framework, kernel, runtime

**Interface**:
A behaviour that plugins implement. It declares a mode: single, at most one plugin, or multi, any number.
_Avoid_: extension point, slot, contract

**Plugin**:
A module that implements an interface.
_Avoid_: extension, adapter, integration

**Product**:
Independent software built on Helyx, in its own repo. It has four layers: Core, its plugins, a default agent that changes the product when its developer asks, and a template for each platform that it opts into (ADR 0015).
_Avoid_: app, application, host

**Mode**:
A named list of plugins. Data, not an interface.
_Avoid_: profile, preset

**Template**:
The generated code of a product for one platform, such as its iOS app: its screens, name, and icon. The product owns it after `helyx new`. Not a Core construct.
_Avoid_: scaffold, boilerplate, skeleton

**Bare layer**:
Everything that Helyx ships to a product: Core, the transport, Hub, the bundled plugins, the default agent, the client core, and the app shell (the agent chat and rollback). A product takes it as versioned dependencies, not as source. Safe mode runs it alone.
_Avoid_: base, core layer, runtime

**Full layer**:
What a product repo adds to the bare layer: its plugins, its template code, and the pieces it ejected.
_Avoid_: user layer, overlay

**Safe mode**:
A start with the bare layer only: the server with no product plugins, or the app in the bare shell with no product views. The app starts in it after 2 launches that crash before it is healthy.
_Avoid_: recovery mode, fallback

**Eject**:
Copying one piece of the bare layer into the product repo, with the developer's approval. The piece becomes product code, and safe mode no longer covers it.
_Avoid_: fork, vendor

## Runtime

**Session**:
One conversation with one agent, named by its session id. When it is persisted, `Helyx.Store` stores it in SQLite WAL (`helyx.db`). Each start of its process is a session instance. Core, the wire, and each plugin say session. A person sees a session as a thread.
_Avoid_: conversation, chat, agent

**Session instance**:
One start of a session process. It owns the transcript, the queues, and the current turn. A resume keeps the session id and makes a new instance, and two Cores can hold one session id with two instances. An event and a snapshot carry the instance id.
_Avoid_: incarnation, generation

**Turn**:
The work from one turn start to its turn end. A turn ends done, aborted, or failed; a session that stops during a turn ends it with no turn end. A session runs one turn at a time.
_Avoid_: run, step, iteration

**Prompt**:
The user messages that open a turn.
_Avoid_: input, query

**Snapshot**:
The session state that a client gets when it subscribes, valid at one sequence number of the session instance.
_Avoid_: state dump, sync

**Session feed**:
The notices that a Core sends to a watcher of it: the `Live` of each session at its open and at each change of status or model, and the events of the types that the watcher names (`docs/features/session-feed.md`).
_Avoid_: subscription, broadcast, observer

**Hands**:
The local process on the session's node that owns a working directory, runs tools for a session, and hosts the provider process (ADR 0003, ADR 0016 §2).
_Avoid_: sandbox, executor, worker

**Device node**:
A paired companion device connected over the wire that exposes remote tools via `node.invoke`; to Core those tools run as normal `Helyx.Tool` calls while the session and model stay on the server (ADR 0016 §2).
_Avoid_: runner, remote hands

**Linked Helyx server**:
A remote Helyx server co-located with a remote workspace (repos, worktrees, and providers) to which cross-machine session operations are forwarded over the wire (ADR 0016 §2).
_Avoid_: runner, remote hands

**Client**:
Anything that renders a session from its snapshot and events and sends prompts to it. A client holds only a rendered copy of the session state. A bundled client, such as the TUI, implements no interface.
_Avoid_: frontend, UI, view

**Provider turn**:
A turn that a provider starts by itself, for example when a background task ends. The session shows it as a turn with no user message, and its turn start names the provider as its origin. It is a Helyx turn. The turn id of an external program is a different thing: a harness program gives an id to each of its own turns, also to a turn that a prompt opens.
_Avoid_: background turn, notification turn

**Steer**:
A message delivered inside the current turn, before the next model call. The provider takes it at its next model call, at most once.
_Avoid_: inject, interject

**Follow-up**:
A message for after the current turn. Each follow-up opens its own turn, in the order it was sent. Steers that the turn did not take open one turn together, before any follow-up.
_Avoid_: queue, pending prompt, next

**Abort**:
Ending the current turn now. A failed turn ends the same way. The queued steers and follow-ups leave the queue and go back to the client.
_Avoid_: cancel, stop, kill

**Background run**:
A tool call that goes on after its start answer. The start answer is the result of the call at once, and the run can live longer than its turn. An abort does not end it; the stop of the session does.
_Avoid_: background task, job

**Place**:
One unit of the limit of 16 background runs of a session. A tool call takes a place before its external work starts. The place stays taken until a turn takes the end of the run, so the places also bound the ends that wait.
_Avoid_: slot

**End**:
The result of a background run: the return value or the crash of its Task. It comes to the session as a user message, and a turn takes it into the transcript.
_Avoid_: completion, exit, notification

**Held end**:
An end that waits for the next prompt and opens no turn by itself. When no turn that is not a compaction is open, ends are held after an abort, a failed turn, a resume, or an end that a turn gave back, until such a turn opens. An open turn that is not a compaction takes an end that is given back, and the end is not held.
_Avoid_: parked end

**Lost end**:
The end that a resume makes for a background run whose start answer is in the transcript with no end: the session stopped while the run ran. It tells the model that the run may have run in full or in part. A resume holds its lost ends.
_Avoid_: orphan end

## Threads and shell

**Thread**:
What a person sees of one session in a client: its Hub record (title, project, marks) and its attention state. One thread names one session id. A client's interface and the Hub record say thread. Core says session. A session that `session_create` started is a thread with a parent (`parent.kind` `"thread"` in its record), and it is in the list.
_Avoid_: conversation, chat, task, inbox item

**Ask**:
A question that a session puts to a person and waits for, such as an approval, a question with options, or a secret. A client answers it with the `answer` operation.
_Avoid_: prompt, request, dialog

**Attention state**:
What a thread asks of the person now: `Needs you`, `Working`, or `Idle`. A client derives it from the session, and nothing stores it. It is `Needs you` while an ask is open, `Working` while a turn is open and no ask is open, and `Idle` in all other cases.
_Avoid_: status, inbox state, unread

**Mark**:
A fact that a person puts on a thread and that the Hub record stores: `Pinned`, `Snoozed`, `Settled`, or `Archived`. A mark changes where the thread is in the list. It does not change the session.
_Avoid_: status, state, flag, label

**Project**:
A named group of threads in Hub. It holds an id, an owner, a name, and an icon, and no other field. It has no untyped metadata. A product that needs more facts for a project keeps them in its own record.
_Avoid_: workspace, folder, repo

**Workspace**:
What the coding product adds to a project on one server: the folder path, the Git facts, and the worktree policy. Hub does not know it.
_Avoid_: project, repo, checkout

**Subagent**:
A session that a tool call of another session started. Its record has a parent link of the kind `"child"`. A client shows it inside its parent thread, never in the thread list.
_Avoid_: child thread, sub-thread, worker

**Shell**:
The part of a native client that the bare layer ships: the thread list, the transcript, the composer, the asks, and the settings. It owns the six regions. With no contribution it is the bare shell.
_Avoid_: chrome, frame, host app

**Region**:
A named place in the shell that a product can fill. There are six: Stage view, Thread facets, Context strip, Inspector, Settings, and Commands. A region with no contribution draws nothing.
_Avoid_: slot, extension slot, panel, zone

**Contribution**:
What a product gives to one region. A contribution is data that the shell draws, such as a facet, a settings row, or a command. Only a Stage view and an Inspector detail can carry view code of the product. A contribution is not a plugin: it implements no interface of Core.
_Avoid_: plugin, widget, extension, slot fill

**Stage view**:
A full view of a product that owns the center of the window, such as a table of contacts. A person opens it from the sidebar. While it is open, the current thread docks on its right.
_Avoid_: page, screen, tab, product view

**Thread facet**:
A typed fact of a thread that a product declares, such as its branch. A thread row shows a facet only when its value differs from the default of the group of the row.
_Avoid_: badge, tag, label, metadata

**Context strip**:
The row under the composer that shows what the next prompt runs with, such as the project, the Workspace facts, and the permission mode. A session that declares no permission mode shows none.
_Avoid_: status bar, toolbar, footer

**Inspector**:
The right side of a thread. Its index is a floating card of at most 8 rows. A row opens its detail in a pane. The card and the pane are never open together.
_Avoid_: drawer, side panel, right sidebar

**Command**:
An action that a person starts from the palette, a menu, or a key. A tool is not a command: a session runs a tool, and a person runs a command.
_Avoid_: action, shortcut

## Providers

**Provider**:
A plugin that produces assistant messages for a session. It runs in its provider process. It is a model provider or a harness provider.
_Avoid_: backend, model, LLM, driver

**Provider process**:
The process in which a provider runs for one session. The hands host it. It lives across turns. It ends when it fails, when the session ends, or when it closes. It closes when it is idle and agrees to close, or when its model is not the model of the session and no turn and no wait runs.
_Avoid_: provider task, provider worker

**Model provider**:
A provider that calls a model API. Helyx runs the turn: the hands run the tools, and when each tool call of an answer has a result, Helyx calls the model again. An answer with no tool calls ends the turn, unless the provider holds a steer for the next model call.
_Avoid_: API provider, native provider

**Model call**:
One request to the model and its answer. A turn of a model provider makes zero or more model calls.
_Avoid_: turn, round, step

**Harness provider**:
A thin control-plane adapter that drives an external CLI agent program, such as Claude Code or Codex. The external program runs its own loop, native tools, and compaction; Helyx wraps it for unified sessions, approvals, UI blocks, and persistence, and may expose optional Helyx tools alongside native tools via standard MCP (ADR 0016 §3).
_Avoid_: subprocess provider, CLI provider, wrapper

**Stream event**:
A fact that a provider sends to the session during a turn, such as a delta, a tool call, a tool result, a Helyx tool request, or a terminal event. Core checks each one before the session uses it.
_Avoid_: chunk, provider message

**Terminal event**:
The stream event that ends a turn: done, or an error.
_Avoid_: final event, stop event

**Stop reason**:
Why an assistant message ended: end turn, tool use, token limit (`max_tokens`), refused (the provider filtered the answer or the model refused it), aborted, or error. Only the session gives aborted and error.
_Avoid_: finish reason

**Helyx tool request**:
A stream event in which a provider asks the session to run one Helyx tool call on the hands.
_Avoid_: tool callback, remote tool call

**Interrupt**:
The provider part of an abort: the session asks the provider to end the turn.
_Avoid_: cancel, stop

**Resume id**:
The id that a provider gives for its own conversation state. Helyx keeps it with the session, and in `Helyx.Store` (`helyx.db`) when persistence is enabled. It gives the id to a later provider process when the transcript shows that the process can continue that state. Otherwise the process starts fresh.
_Avoid_: harness session, provider thread, external session

**Resume label**:
What Helyx keeps for the last resume id of a provider: the resume id, the number of assistant messages before the provider gave it, and the number at the last compaction of the provider under that id, if any. The label and the transcript decide if a later provider process gets the id.
_Avoid_: harness session entry

**Model ref**:
The string that names a model for a session, in the form `provider/model`. The prefix is the provider id, and the rest is the model.
_Avoid_: model id, model name, model string

**Provider id**:
The prefix of a model ref, which selects the provider plugin. It is durable: `Helyx.Store` keys resume ids by it.
_Avoid_: provider name, provider key

**Model**:
The part of a model ref after the first slash.
_Avoid_: model name, engine

## Transcript

**Transcript**:
The ordered messages of a session. Append-only.
_Avoid_: history, log, messages, context

**Message**:
One of user message, assistant message, or tool result message. A message holds content blocks.
_Avoid_: entry, turn, chat message

**Content block**:
One of text, thinking, or tool call. The provider-neutral unit of message content.
_Avoid_: part, chunk, segment

**Entry**:
One persisted row of a session in `Helyx.Store` (`session_entries` in SQLite WAL `helyx.db`): a message or a session entry such as a model change, compaction, resume id, or hook record, ordered by sequence number.
_Avoid_: record, row, event

**Context**:
What a provider sees on one call: the system prompt, the messages, and the tool specs. The session builds it from the transcript, and the model context and compaction plugins can change it. A harness provider may use only the messages.
_Avoid_: prompt, window, history

**Compaction**:
Shrinking the context of one provider call so it fits the model. The transcript does not change. A provider that keeps its own history compacts that history itself, when the session asks or by itself, and the session records the fact.
_Avoid_: summarization, pruning, truncation

## Events

**Event**:
A fact emitted by a session that clients render from. Every event carries the session id, the session instance id, and a sequence number within the instance.
_Avoid_: message, notification, update

**Tool**:
A plugin that the hands can run on behalf of a session. A tool has a name, a description, and a parameter schema.
_Avoid_: function, action, command, capability
