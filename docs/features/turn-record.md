# Turn record

Ticket #553. Status: the five decisions below were decided by the owner on 2026-11-06 (decision comment on #553): each takes the proposal of this doc. The facts behind the options are in `docs/research/turn-record.md`.

## Goal

A user who opens an old session cannot see what the model got on a turn. The ModelContext builds the system prompt again before every provider call (`Helyx.ModelContext.Default.build/2`: the base prompt, optional caller-supplied docs, the session section, the skills catalog, and the context files, read from the disk at each build), and earlier sessions did not store it. A later edit to `AGENTS.md` hides what an earlier turn read. Since #490 a summary also stands in place of older messages.

With this feature `Helyx.Store` (`session_entries`) holds the system prompt of each provider call, so a reader (or a JSONL export via `Helyx.Store.export_jsonl/2`) can give, for any assistant message, the system prompt and the summary that the model got.

What the model got on a call is:

1. the `system` of the context that Core sent (`Helyx.Context.system`, after the ModelContext and the Compaction plugin, `Helyx.Session.Stream.prepare/4`): **new**, the `system_prompt` entry;
2. the summary that Core passed to the Compaction plugin (`opts[:summary]`): already stored, the last `summary` entry before the call (`summary-compaction.md`, "Session store");
3. the messages: already stored, the entries up to the call.

Entries are ordered in sequence in `Helyx.Store`, so the prompt of a call is the last `system_prompt` entry before the call's assistant message, and its summary is the last `summary` entry before it. Both are derived from order; no entry stores a separate reference.

## Decisions

### 1. What the store records — decided by the owner, 2026-11-06

**Decision.** The full text, once when it changes. Before the session sends a context to the provider (the submit of a turn and the answer to a context request), it compares the `system` of that context with the last one it wrote; when they differ, it appends one `system_prompt` entry with the text. An unchanged prompt writes nothing. The session store state keeps the SHA-256 of the last written text (32 bytes), not the text, for the comparison ("The hash" below).

**Reason.** The prompt of the bundled ModelContext changes only when a context file, a skill, the model, or the session directory changes, so most calls would write the same text again. Writing once per change keeps storage and resume load time from growing with the number of calls. Entry order gives the reference for free: a stored reference is a second fact that can disagree with entry order.

**User story.** The user runs a session of 50 turns with 400 tool calls and edits `AGENTS.md` once in the middle. The session gains two prompt entries, not 400. Later the user inspects the session (via `Helyx.Store.export_jsonl/2` or SQLite) and, for the assistant message of turn 30, finds the prompt that the model had: the second entry, with the edit.

### 2. The size bound of the stored text, and what happens over it — decided by the owner, 2026-11-06

**Decision: the cap.** 262,144 bytes (256 KiB) of text in one entry, a Core bound in `Helyx.Store`. `Helyx.Context.system` has no Core bound (any ModelContext can return any string), so the bound must hold where the text enters storage. The bundled ModelContext stays under it (row "system prompt of the bundled ModelContext" below), so the cap cuts only a prompt of another plugin.

**Decision: over the cap at the write.** The entry holds the first 262,144 bytes, cut on a character boundary, and `bytes`, the size of the whole text, so a reader sees that it was cut and by how much. The comparison of decision 1 uses the hash of the whole text, so a change after the cut still writes a new entry.

**Over the cap at a resume.** `Helyx.Store.load_session/2` skips `system_prompt` entry payloads entirely (decision 3), so an oversized or edited `system_prompt` row never blocks resuming the session.

### 3. How a resume uses it — decided by the owner, 2026-11-06

**Decision.** A fresh build, as today. The entry is a record only: `Helyx.Store.load_session/2` does not keep `system_prompt` text in memory, and the first provider call after a resume writes one entry because a resumed session starts with no last hash. That entry is the prompt of the resumed session, so a reader needs no rule across resumes.

**Reason.** The prompt names the session directory and the model, and reads the context files and skills of now. A replay of the stored prompt would hide an `AGENTS.md` edit made since, which is the opposite of what the user expects from a context file.

### 4. How the user sees it — decided by the owner, 2026-11-06

**Decision.** Storage only (SQLite `session_entries` and JSONL export via `Helyx.Store.export_jsonl/2`, where `jq` reads `select(.type == "system_prompt")`). A view in the TUI or a wire call comes later, in its own ticket.

### 5. Compatibility — decided by the owner, 2026-11-06

Sessions with no `system_prompt` entry load as before, and their record has no prompt for those turns.

## Interface changes

They follow the decisions above.

**Session store entry (`Helyx.Store` / `session_entries`):**

```json
{"type": "system_prompt", "id": "…", "parent_id": "…", "system": "…", "bytes": 1234}
```

- `system`: the prompt text, valid UTF-8, at most 262,144 bytes, or `null` when the context has no system prompt (no ModelContext, or one that returns nil). A change between text and `null` is a change.
- `bytes`: the byte size of the whole text, a non-negative integer; 0 for `null`. `bytes` is larger than the size of `system` only for a cut text.
- Written by the session process, before the context goes to the provider, after the prepare Task's result is checked. Never written by a summary call: its context is not a turn's (out of scope).

**Load (`Helyx.Store.load_session/2`).** `system_prompt` entries are ignored during transcript load (decision 3), so they add no memory to the resumed session and an oversized payload never blocks resuming.

**The hash.** The session store handle tracks `system_hash`: the SHA-256 of the last written text, `nil` for a `null` entry, or `:unset` at start/resume. `Helyx.Store.append_system_prompt/2` is a no-op when the hash matches, and updates `system_hash` only after a successful write. A session without persistence writes and hashes nothing.

**The system prompt must be valid UTF-8.** `Helyx.Session.Stream.prepare/4` rejects a context whose `system` is a binary that is not valid UTF-8, as it rejects one that is not a string: `{:bad_context, :model_context}` or `{:bad_context, :compaction}`, and the turn fails. `Helyx.Context.system` is typed `String.t()`, and the JSON encode of the entry raises on such bytes, which would crash the session at the write. No bundled plugin makes such a text.

**No ModelContext.** The context has a `nil` system, and the first call writes a `null` entry. Without it a resumed session whose earlier prompt was a text would show that text as the prompt of its later calls.

**Accepted hole: a context request with an open assistant message.** The contract of a context request lets a provider ask while an assistant message is open (`one-provider-path.md`, "A fresh context"). That message is written when it closes, after the new entry, so the record names the new prompt for a reply that the model wrote under the old one. Only `Helyx.Provider.Loop` sends a context request, and it sends `message_end` before it whenever the message has content (C2), and its overflow request comes before any content; so no bundled provider makes this state.

**No change** to events, the snapshot, the wire, or any plugin interface.

**Write failure.** As for every append: a failed write turns persistence off for the session with the one notice, and the turn goes on (`coding-agent.md`, the write-failure rule). The hash is updated only after a write that succeeded.

## Replaced mechanism

None.

## Bounds

| What | Bound | Over the bound | Enforced in |
| ---- | ----- | -------------- | ----------- |
| text of one `system_prompt` entry, at the write | 262,144 bytes | the first 262,144 bytes, cut on a character boundary, with `bytes` the whole size (decision 2) | `Helyx.Store` |
| text of one `system_prompt` entry, at a resume | skipped on load: the resume keeps nothing of the entry | ignored on resume (decision 2) | `Helyx.Store` |
| the system prompt of a context, at the boundary of the plugins | a string of valid UTF-8, or nil; no size bound in Core: only the store entry has the cap | `{:bad_context, plugin}`, the turn fails | `Helyx.Session.Stream.prepare/4` |
| system prompt of the bundled / coding ModelContext | the sum of its caps: the context files 102,400 bytes (`2 * Helyx.Text.max_bytes()`), the skills catalog 16,384 bytes, the session section 4 lines and (when supplied) the docs section 4 path lines of at most 4,096 bytes each (32,768 bytes), and the caller's fixed base prompt / docs map text (about 1.5 KB for `CodingAgent.ModelContext`): about 153 KB, under the entry cap | not reached by the bundled or coding plugins | `Helyx.ModelContext.Default` and its callers (`CodingAgent.ModelContext`, `Helyx.ModelContext.ProductAgent`) |
| growth of stored entries per provider call | 0 bytes when the prompt did not change; one entry when it changed | none: bounded by the number of calls, as messages are | the session |
| growth per resume | one entry at the first provider call after the resume (decision 3) | none | the session |
| hash of the last written text | 32 bytes, in the session's store handle | none | `Helyx.Store` |
| a later view of the record | out of scope (decision 4); a view must hold the 262,144-byte bound in its render path, not only at the read | — | — |

## Ownership

No new resource. The entry is one more row appended to `session_entries` in `Helyx.Store` (`<sessions_dir>/helyx.db`, SQLite WAL).

## Out of scope

- A view of the record in the TUI or over the wire (decision 4). No ticket yet; the owner decides.
- The tools of a call (`Helyx.Context.tools`): their specs come from the registered tools and active MCP sources.
- Messages that a plugin adds to a call and that are not in the transcript: the recall message of the Memory plugin, and the skills that `Helyx.ModelContext.Default` carries in front of the first kept message after a summary. A reader cannot rebuild them from the store.
- The context of a summary call: the summary entry records its result.
- What a harness provider does with the prompt: under ADR 0016 §3, harness providers manage their own native system prompts.
