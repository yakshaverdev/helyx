# Helyx.Hub

Ticket #868, part of #853. The decisions of ADR 0010 (`docs/adr/0010-hub.md`) hold; this doc gives the codec, the schema, the rules, and the bounds that it leaves to the feature doc (ADR 0010, Consequences, item 1). Tickets #869 (Hub, users, records, the authority of the transport, the store) and #870 (schedules and wake-ups) build from it.

## Goal

`Helyx.Hub` is a bundled module in `plugins/bundled` that a product starts beside Core and `Helyx.Transport.WebSocket`. It gives the server users and their credentials, a record for each session (owner, project, title, labels, visibility, archive), search over the records, and schedules that prompt a session at a time. It uses only the public session API and the server-management API (`Helyx.Session`, `Helyx.Sessions`); Core never names it, and the transport knows it only as an authority (decision 5).

User stories:

- A user starts a session on the laptop, gives it a title and the label `release`, and finds it on the phone with `hub.records.search`. Another user of the same server gets no record of it in a search, no line of it in `sessions.live`, and `session_not_found` when the user subscribes to its id.
- A user saves a prompt that runs each day at 08:00 UTC in one session. The server stopped the session overnight; at 08:00 Hub resumes it and prompts it once, and the user reads the result in any client.
- The single user of `helyx serve` runs `helyx -p` in a folder, and an agent call of a session starts a child. Neither start goes through Hub; the user sees both sessions, as before Hub.

### Decisions

1. **Users.** A user is a row of the store: an id that Hub makes (12 characters, the base64url of 9 random bytes, the shape of a session id), and a name of 1 to 64 bytes of UTF-8 with no control character, unique in the Hub. A Hub holds at most 64 users. Users are made and removed with the Elixir API of Hub (`Helyx.Hub.add_user/2`, `remove_user/2`), which a product puts behind its own command; the wire has no operation that makes a user. Reason: the wire carries no secret (decision 2), and a user with no token cannot connect, so the step that makes a user is the step that shows its first token, on the terminal of the operator. One user is the **default owner** of the Hub: the option `:default_owner` names it, and Hub makes it at its start when the store does not hold it. The default owner cannot be removed. Every user of a Hub runs tools as the OS user of the server: Hub separates records and access, not folders or processes. The isolation of one user from another is executor assignment (ADR 0010 §2, after #856), out of scope here.

2. **Credentials: tokens first.** A token is the text `<token id>.<secret>`: the token id is 12 characters, the base64url of 9 random bytes, and the secret 43 characters, the base64url of 32 random bytes, with no padding; 56 characters in all. `Helyx.Hub.create_token/3` makes one for a user and returns its text once; the store keeps the token id, the user, a name of 1 to 64 bytes of UTF-8, the time it was made, and the key, `SHA-256(token text)`, never the text. A user holds at most 16 tokens. A user lists the ids and names of its tokens and revokes one over the wire (`hub.tokens.list`, `hub.tokens.revoke`); no frame makes a token or carries its text. Reason: the rule of ADR 0008, revision of 2026-10-18, holds for every credential of a user (ADR 0010 §3). The key in the store gives the access that the token gives: the store file has mode 0600 in a folder that its group and other users cannot write (decision 9), the trust boundary of the session files. OIDC comes later, when a deployment needs it (ADR 0010, Consequences, item 5).

3. **The proof in `hello`.** The proof is the proof of protocol 3 (`docs/features/wire-protocol.md`, Connection): the base64 of HMAC-SHA256 with the key `SHA-256(token text)` over the 32 bytes of the nonce. `hello` gets the optional field `token`, the token id, so the authority finds the key without a scan. A `hello` with `token` is checked against the key of that token. A `hello` with no `token` is checked against the **server token**, the option `:server_token` of Hub, a closure that returns the token text as `child_spec/1` of the transport does, and its user is the default owner; a Hub started with no server token closes such a connection with `4401`. An unknown token id, a revoked token, a missing proof, and a wrong proof all close with `4401`, after the authority computed an HMAC with a key of 32 random bytes for an unknown id, so the answer does not tell whether the token id exists. The proof is compared in constant time, as today. **A paired client is the default owner:** the public listener has no token of a user, so the pairing of a client proves its key (`docs/features/pairing.md`), and the authority gives it the credential of the default owner, `%{user: default_owner, token: nil}`, the credential that a connection with the server token gets. Its operations are the client operations of that user, and a client link for another user is not built. Reason: `helyx serve` keeps its server file and its TUI connect (`docs/features/serve.md`, decisions 7 and 8) and gives the server token to Hub in place of the transport; a phone or a second user gets a token of its own, which a revoke ends alone.

4. **Visibility.** A record has one of two values. `"private"`, the default: only the owner reaches the session. `"hub"`: every user of the Hub can read the session: list it, subscribe to it, read its history, and read its record. Only the owner writes: a prompt, a steer, a follow-up, an abort, a model change, a compaction, an answer, a stop, a resume, a record change, and a schedule. A reader can `subscribe` and read `history` only while the session runs, as for any client, and cannot resume it: a stopped session of another user shows its record and its line in `sessions.saved`, not its transcript. Reason: several humans in one session are out of scope (ADR 0010, Consequences); a team still needs to watch a session that another user runs.

5. **The authority of the transport.** The transport gets the option `:authority`, `{module, arg}`, where `module` implements the behaviour `Helyx.Transport.WebSocket.Authority` of the transport; `Helyx.Hub.authority/1` gives the value for a Hub. The transport names no Hub module. A transport with `:authority` takes no `:token`: both give `{:error, :invalid_options}`, and an address that is not loopback needs one of the two. A transport with no authority keeps the server token of ADR 0008 §6 and answers every `hub.*` operation and `records.subscribe` with `unknown_op`, and `records.unsubscribe` with `unknown_sub` (a client that never subscribed has no subscription to end).

   Each callback runs in the process of the transport that calls it, never in the Hub process. It reads and writes the store through **Hub calls**: a call to the Hub process with a timeout of 5,000 ms. Each callback makes one Hub call. Before it, the `check` of a `start` or `resume` looks up whether the session runs (`Helyx.Session.pid/1`, a Registry lookup), and the `check` of a `resume` of a folder first scans the folder in the caller (decision 7). A Core call (`Helyx.Sessions.list_saved/2`, `list_live/1`) never runs in the Hub process, so a slow session stalls no other user. The **admission count** is derived from the live callers, not stored: before it sends, the caller reads the mailbox length of the Hub process (`Process.info(hub, :message_queue_len)`), and at 1,024 or more it gets `busy` at once and sends nothing. No counter exists, so a caller that dies leaves nothing behind: a call that it never sent never counted, and a call that it sent stays in the mailbox until Hub takes it, and drops it when it is late. Callers that read at the same moment can each send one call past 1,024, so the mailbox holds at most 1,024 calls plus one for each live caller: the 1,024 requests in flight and 64 `hello` of the transport, the 4 delivery Tasks (decision 12), and the callers of the Elixir API, which for the tools of #859 are at most the 8 calls at once of a turn in each of the 64 sessions of the Core, 512; at most 2,628 calls. A product that calls the Elixir API from processes of its own adds one call for each of them: the Elixir API is called by trusted code in the VM of the product, as every other Core API is, and the product bounds its own callers (decision of the owner of 2026-11-06 on #868; Accepted holes). The wire keeps its numbers, and Hub stores no count of callers. Each call carries its deadline; Hub drops a call that it takes at or past the deadline, before it reads or writes anything, as Core drops a late session call (`docs/features/session-lifecycle.md`, "Late calls"), and the store rolls back a write whose transaction reaches its commit at or past the deadline, with the answer `timeout`. The deadline is 4,000 ms after the send, and the caller waits it and a margin of 1,000 ms, the 5,000 ms of the Hub call, so it gets the answer of every write that committed. So a client that got `timeout` gets no late change of state, but for a commit that takes longer than the margin (Accepted holes). The callbacks:

   - `hello(arg, hello)` with `%{nonce: binary, token: String.t() | nil, proof: String.t() | nil, connection: pid}`: `{:ok, auth}` or `:error`, where `auth` is the credential of the connection, `%{user: user_id, token: token_id | nil}` (nil for the server token), opaque to the transport, which passes it to every later callback as `user`. It runs in the connection process, after the protocol check and in place of the proof check of today. `:error` closes with `4401`. An exit of the Hub call (a timeout, a Hub that is down) and `busy` close with the new code `4503`: the client connects again later. Hub monitors the connection pid from `{:ok, auth}` on (decision 13).
   - `paired(arg, kind, name, connection)`: optional. `{:ok, auth}` for a peer whose key the pairing of the public listener checked, or `:error` (`4401`) and `{:error, :busy}` (`4503`). The Hub gives the credential of the default owner, `%{user: default_owner_id, token: nil}`, so a paired client acts as that user, and adds the connection to the connections of decision 13, so a change of access closes it (`docs/features/pairing.md`).
   - `check(arg, user, op, params)`: `{:ok, params}`, `{:error, code}`, or `{:close, 4403}`. Its Hub call first checks that the credential still holds: the user exists, and its token, when it has one, is not revoked. A credential that no longer holds gives `{:close, 4403}`, and the transport closes the connection with that code instead of a reply; `run` and `result` check the credential the same way. So a revoke ends the use of a token at its next request, also after a restart of Hub, which loses the monitors of decision 13. It runs before every `req`, a `subscribe` too, in the worker of the request or in the subscription process, after the transport checked the params and before the Core call. `{:ok, params}` can give other params of the same operation: the `resume` of a folder becomes the `resume` of an id (decision 7). The transport does not check them again: the authority makes them from params that the transport checked, and a value that only Core checks still meets Core. `{:error, code}` is the reply of the request; an exit is `timeout`. `unsubscribe` gets no check: it acts on a subscription of the connection.
   - `run(arg, user, op, params)`: `{:ok, result}` or `{:error, code, text}`, for an `op` that starts with `hub.`. The transport checks only that `params` is an object and the decode bounds of the frame; Hub checks each param at its entry (decision 6, Bounds), so `bad_params` of a `hub.*` operation is Hub's answer.
   - **The order of the checks.** The params come first, the access second: the transport checks the params of a session operation before `check`, and Hub checks every param of a `hub.*` operation, its shape and its bounds, before it reads any session, record, project, token, or schedule that the params name. So `bad_params` depends only on the request, never on an object of another user, and an object that the user may not reach gets the answer of a missing one only after its params passed.
   - `result(arg, user, op, params, result)`: `{:ok, result}` or `{:error, code}`, after a Core call of `sessions.live`, `start`, or `resume` succeeded. It filters the list of `sessions.live` and writes the record of a started session.
   - `sessions.saved` under an authority goes to `run`, not to the Core call of the transport: the authority makes the page itself from the store, and for the default owner also from the scan of Core (decision 7). A page that Core made and that a filter then thinned would carry a cursor of a session that the user may not read, and the scan of Core takes the newest files of every user, so the sessions of one user would push the sessions of another out of its list.
   - `release(arg, user, op, params)`: `:ok`, after the Core call of a `start` or `resume` that `check` passed failed or exited, so the reserved place of decision 14 goes back at once.
   - `close(pid, code)`, a function of the transport, not a callback: the authority closes a connection with `4403` when the access of its user changes (decision 13). It sends the connection the message of a close that a writer decides, so the frames that the connection took before it run first (`wire-protocol.md`, Close codes).

   The deadline of an operation (`wire-protocol.md`, Deadlines) starts after `check` and ends with its Core call; `check` and `result` have their own bounds beside it: one Hub call each, 5,000 ms, and for the `check` of a `resume` of a folder the scan of `Helyx.Sessions.list_saved/2` first, 10,000 ms, the deadline of `sessions.saved`. The `run` of `sessions.saved` under an authority holds the same scan, 10,000 ms, and one Hub call, 5,000 ms, so it replies within 5,000 + 15,000 ms. So a `start` replies within 5,000 + 30,000 + 5,000 ms, a `resume` of a folder within 15,000 + 30,000 + 5,000 ms, and every other operation within 5,000 + its deadline + 5,000 ms. A `hub.*` operation has the deadline of 6,000 ms of "every other operation", which holds its one `run` call. Reason: the deadlines of protocol 3 are derived from Core bounds; a Hub call is a separate bound, stated once.

   The Elixir API of Hub for a product and for the tools of #859 (`start_session/3`, `authorize/4`, Interface changes) runs the same `check`, Core call, and `result` as the wire, so a start through a tool meets the same caps.

6. **The `hub.*` operations.** One namespace on the same wire (ADR 0010 §3), protocols 6, 7, and 9. The codec is under "Interface changes". Hub answers a session that the user may not read with `session_not_found`, as a session that does not exist, and a write to a session that the user may read but does not own with `forbidden`: such a user already sees the session, so the code tells nothing new. Records, projects, tokens, and the user are the ops of #869; schedules are the ops of #870; event subscriptions are the ops of #921 (decision 17).

7. **The session operations under a Hub.** They keep their codec. Access as decision 4:

   | Operation | Rule under a Hub |
   |---|---|
   | `sessions.live` | the live sessions that the user may read |
   | `providers.list` | any user: the providers of the Core, with no filter |
   | `commands.list` | any user, as `start` takes any folder: slash commands and skills discovered for `(cwd, provider)` |
   | `worktrees.list`, `worktrees.remove` | any user, as `start` takes any folder: the worktrees of a repository, and the removal of one under the worktree root of the server |
   | `sessions.saved` | made by the authority (decision 5, `run`), in the caller, from one source, filtered by access before the page and the cursor are made, so `items` and `next` hold only sessions that the user may read. **The records**, for every user: one Hub call reads the records that the user may read (its own, and the `"hub"` records of other users), of the folder `cwd` when the request names one, newest `active_at` first, then by session id, after the client's `after`, at most `limit` + 1 rows. The owner and the visibility are columns of the query, so the sessions of another user take no place in the page of a user and push none of its sessions out. An item of a record is its `cwd`, `model`, and `prompt` and its `active_at` as `mtime` (Store schema). **The sync**, for the default owner only and before the Hub call: one call of `Helyx.Sessions.list_saved/2` (backed by `Helyx.Store`) with the `cwd` of the request and `limit: 256`; the Hub call writes the row of each session that has none, with its `updated_at` as `active_at` and its stored `prompt` (decision 8), so the page reads one source. The page is the first `limit` after `after`, and `next` is `<active_at>:<session id>` of its last item, null when the query holds no more. An `after` of the client is parsed with the rule of Core (an integer, `:`, a session id; else `bad_params`) and only compared, so a cursor that a client makes tells it nothing. The transport gives this `run` the deadline of 15,000 ms (the Core call of 10,000 ms and the Hub call of 5,000 ms), and it takes the encoder slot of the connection as `sessions.saved` does (`wire-protocol.md`, Bounds, "request results per connection") |
   | `start` | any user, within the caps (Bounds); `result` writes the record when the user is not the default owner (decision 8); a `start` with a `worktree` records the folder of the session in the new worktree |
   | `resume` `{id}` | the owner; any other user gets `not_found`, the answer of `resume` for a session that does not exist. A session that runs is attached, as today, also at the cap of decision 14 |
   | `resume` `{cwd}` | the `check`, in the caller, makes it the `resume` of the newest session of the folder that the user owns: one Hub call reads the record of the user with that `cwd` and the newest `active_at`; for the default owner, one call of `Helyx.Sessions.list_saved/2` for the folder with the limit 256 goes first, and the Hub call writes the row of each saved session that has none, so every session of the folder has a record and the newest `active_at` wins. None gives `not_found`. Newest is the order of `sessions.saved` under a Hub, not the `started_at` order of Core's `Helyx.Store.pick/3` |
   | `subscribe`, `history` | a user who may read; any other gets `session_not_found` |
   | `prompt`, `steer`, `follow_up`, `abort`, `set_model`, `set_mode`, `compact`, `answer`, `stop` | the owner; a reader gets `forbidden`, any other user `session_not_found` |
   | `unsubscribe` | no check |

   The check before `subscribe` guards the event stream with the same rule as the record (ADR 0010 §3). The error codes that the session operations gain under a Hub, for the op table of `wire-protocol.md`:

   | `op` | new errors |
   |---|---|
   | `start` | `too_many_records` (`too_many_sessions` is there already and also answers the cap of decision 14) |
   | `resume` | none: the cap of decision 14 answers `too_many_sessions`, a refusal `not_found` |
   | `prompt`, `steer`, `follow_up`, `abort`, `set_model`, `set_mode`, `compact`, `answer`, `stop` | `forbidden` |
   | `sessions.live`, `providers.list`, `commands.list`, `worktrees.list`, `worktrees.remove`, `sessions.saved`, `subscribe`, `history`, `unsubscribe` | none |

   Every operation can also answer `busy` when the mailbox of Hub is at its admission bound (decision 5); `busy` is in the list of every operation already.

8. **A row at each start: the default owner.** Hub watches the session feed of its Core (`docs/features/session-feed.md`). A `Live` of a session whose `cwd` and `model` pass the bounds of a record writes its row the first time Hub sees it, with the default owner of the Hub, no project, no title, no labels, `"private"`, not archived, and moves its `model` and `active_at` at each later change of status or model. The owner, title, labels, project, prompt, `created_at`, and parent of a row that exists stay. So every session of the Core has a row: a start through Hub, a child of the agent tool (`Helyx.Sessions.start/2` with `:parent`, `docs/features/agent-tool.md`), a print run (`helyx -p`, which runs in its own node, `docs/features/tui-attach.md`, decision 12), a session that a product starts with the session API, and every session from before the Hub, whose row the `Sync` of its session or the scan writes. A start of a user who is not the default owner sets that user as the owner of the row, whether its own write or the feed's row of the same start came first: `put_record` is an upsert of the owner. Under `helyx serve` the default owner is its single user, so that user sees every session, as before Hub.

   The derived answer stays for one check only: an access check that knows only that a session runs (`Helyx.Hub.Rules.access/3` with `exists?`), such as the write operations of decision 7, answers with the default owner and writes nothing. Every read that can find the header writes the row first: `hub.records.get` and `hub.records.update` of a session that the existence check found, and the scan of `sessions.saved` and the `resume` of a folder for the default owner. So a session that Hub has not seen yet is still the default owner's, with no write that can fail or race.

   **The record shape.** A record gives a client what a sidebar needs in one call: `session`, `owner`, `project`, `title`, `labels`, `visibility`, `archived`, `created_at`, `updated_at`, the session facts `cwd`, `model`, `prompt`, and `active_at`, the `parent` link, and the `status`. `parent` is nil, or the session and the kind of the link: `"child"` for a session of a tool call (the `parent` field of `Helyx.Sessions.Live`, `docs/features/agent-tool.md`), and `"thread"` for a session that `session_create` started (`docs/features/coordinator.md`). A `Live` of the feed writes the child link at the insert of a row and changes no parent on a conflict; a start with `:thread_of` writes the thread link in its upsert. The repair path writes the child link of the header it found too; a thread link is in no header, so a row that the repair path writes again has none (Accepted holes). The parent, `cwd`, `model`, `prompt`, and `active_at` of a record are read only: `hub.records.update` changes none of them.

   **The status is derived.** An entry of the live set (decision 14) holds the `"idle"` or `"running"` of the last `Live` of its process, a session with an open ask is `"waiting"`, and a session with no entry is `"stopped"`; the record reads that status at each answer and never stores it (`docs/features/live-records.md`). So a status change moves the record with no write, and a session that stops has no entry and shows `stopped`.

   A found session whose row the store did not write, because the write failed or passed its deadline, answers the error `failed`, not a record of the default owner with no row: the record has no `stored` field to tell a stored row from one the store does not hold, so it does not answer a record that it cannot read back. The next get writes the row.

   Reason. The feed gives a notice of every start and every status change, so a row at each start holds now, and a row gives a client the `cwd`, `model`, `prompt`, and `active_at` of the session in the listing. The notices can still be lost: a drop at the bound of the feed (`session-feed.md`, "Bounds"), a write that fails, a write past its deadline, a print run in another VM, or a file from before Hub. The repair path writes the row for each of them, at the next scan of `sessions.saved`, the next `resume` of a folder, or the next `hub.records.get` or `hub.records.update` of the session. The default owner is the operator of the server, who can read every session file in the data folder anyway, so no session becomes visible to someone who could not read it before. The rows of the default owner have no cap: the session files bound them, and a file of a deleted session stays listed until a resume gets `not_found` (Accepted holes).

   **No record for a session that does not exist.** Before Hub answers with a derived record for an id that has no row, a check confirms that the session exists: it runs (`Helyx.Session.pid/1`, a Registry lookup), or `Helyx.Store` holds its session row in `<sessions_dir>/helyx.db`. **One rule: before every operation on an id that has no row, Hub runs this check, and an id that it does not confirm gets the answer of a refused session before any Core call:** `session_not_found`, and `not_found` for `resume`. The check runs in the caller, in `check` (decision 5) for the session operations and before the Hub call for the `hub.*` operations, after the params check of the transport or of Hub and before any other step. Operations that need a running session (`subscribe`, `history`, and the write operations of decision 7) confirm only that it runs (`Helyx.Session.pid/1`); `resume` `{id}`, `hub.records.get`, `hub.records.update`, `hub.records.delete`, and `hub.schedules.create` confirm that it runs or exists in `Helyx.Store`. So for every user, the default owner too, an id with no session and a private session of another user give the same answer with the same text, whatever the other params hold.

   A Core with no data folder has no `Helyx.Store`: only a running session exists. When Hub writes a row at a get or update of a session that has none, it takes `cwd`, `model`, `prompt`, and parent metadata from the `Helyx.Store` row, or, for a running session of a Core with no data folder, from `Helyx.Sessions.list_live/1`.

   **A record whose session is gone.** The listings read the Hub store, so a record stays listed if its underlying session row was deleted; the first `resume` `{id}` or wake-up that gets `not_found` from Core makes Hub delete the record row.

   Consequences. On a Hub of several users, a child that the agent tool starts in a session of another user is owned by the default owner: the other user reads the final text of the child in the tool result of the parent, but cannot subscribe to the child. A start of that user that Hub saw but whose record write failed (decision 5, `result`) goes to the default owner too (Accepted holes). `hub.records.delete` removes a row, and the session goes back to the default owner.

9. **The store.** `Helyx.Hub.Store.SQLite` is Hub's SQLite store, backed by `exqlite` in standard WAL mode (`journal_mode = WAL`, `synchronous = NORMAL`, `foreign_keys = ON`, `busy_timeout = 5000`). The Hub process is the only caller of the store, so cap checks and inserts run atomically in one process:

   - **Under `helyx serve`**: `<data folder>/helyx.db`, shared with Core (`:sessions_dir`). The server lock (`server.lock`) makes one server per data folder (`serve.md`, decision 4).
   - **Outside `helyx serve`** (a product that starts Hub itself): the option `:path`, default `<sessions_dir>/helyx.db`. File stores require a regular file (or missing path, created with mode `0600`) and enforce mode `0600` on the DB file and any existing `-wal`, `-shm`, or `-journal` sidecars; non-regular paths fail with `{:error, {:invalid_option, :path}}`. Standard SQLite WAL + `busy_timeout = 5000` handles concurrency without a separate Perl `flock` daemon or `locking_mode = EXCLUSIVE` dance.
   - **A Core with no data folder** (`:sessions_dir` nil, and no `:path`): the store is an in-memory SQLite database (`:memory:`), which ends with the Hub process. A product that wants lasting users passes `:path`.

   Component schema versions are stored in `_helyx_meta` (`component = 'hub'`, `version = 1`), so Core and Hub share `helyx.db` safely in any startup order. Unknown versions or unrecognized databases stop startup with `{:error, {:store_version, n}}`.

10. **Routing.** A Hub serves one Core, its option `:core`, and every session id routes to that Core. A product with several Cores in one node starts one Hub and one transport for each, each Hub with its own store: two Cores can hold one id with two instances (`CONTEXT.md`, "Session instance"), and one record over two instances would give one owner to two sessions. A client reaches one Core through the transport that it connects to. The map across nodes waits for a deployment with more than one node (ADR 0010 §2).

11. **Schedules** (#870). A schedule belongs to a user and a session that the user owns, and holds a prompt of at most 16,384 bytes, the next time `at` (POSIX seconds, UTC), and `every`: null for one run, or a period of 300 to 2,678,400 seconds (31 days). After each run the next time is `at + every`, then again until it is past now, so a stop of the server that spans several periods gives one run, not one for each. A period is in seconds of UTC: "each day at 08:00" in a zone with daylight saving moves by one hour twice a year. For that, a schedule can hold a local wall-clock rule in place of `every` (#915): `timezone`, an IANA zone name of at most 64 bytes that the `tz` database knows, `local_time`, `"HH:MM"` from `00:00` to `23:59`, and optional `weekdays`, ISO days from 1 (Monday) to 7 (Sunday). With a rule, `at` is optional and is the earliest run; each next time is `Helyx.Hub.Schedules.next_local_run/3`: the first local `local_time` of one of the weekdays strictly after the later of now and the last `at`. A local time in a spring-forward gap runs at the first instant after the gap (02:30 in `America/New_York` on 2026-03-08 runs at 03:00 EDT), and a local time that a fall-back gives twice runs once, at the first of the two. A schedule of a session that the user no longer owns (a record delete) ends at its next run with the outcome `refused`: its row keeps the outcome with no pending wake-up, as a schedule of one run after its run, so the user reads it in `hub.schedules.list` and deletes it. Every `refused` run ends its schedule so (decisions 8 and 12). A user removed takes its schedules with it (Store schema), and Hub kills their delivery Tasks.

12. **Wake-ups** (#870): at most once (decision of the owner of 2026-11-06 on #868). A wake-up is the run of one schedule at one time. Its delivery id is a random id that Hub makes for each pending wake-up, the base64url of 9 random bytes (12 characters), kept in the schedule row; it is the `id` of the product origin of its prompt, `origin: %{kind: :product, id: delivery_id}` of `Helyx.Session.prompt/3`. The delivery id names no schedule and no run: Core keeps the origin in the message, and the wire sends it in events and `history` to every reader of the session (decision 4), so an id made of the schedule id and the run number would show a reader of a `"hub"` session the private schedule of its owner and its run count. Hub sends a wake-up into its session at most once and never sends it again, with one exception: the first prompt call proves that the session took nothing because no process held its id (`{:error, {:stopped, :noproc}}`) or because it stopped for idleness (`{:error, {:stopped, {:shutdown, :idle}}}`, the reason that the idle stop gives a caller). Then the Task loads the session through `Helyx.Hub.resume/3` and sends the prompt again, once, so a stop at the moment of the send does not lose the wake-up (`Helyx.Send.text/3`, `docs/features/idle-unload.md`). The second send is safe because the first took nothing: a session that took the text may have written the user message of its turn (`TurnLoop.admit/3`), and a call that ends after that gives another reason (`:killed`, `:normal`, or the crash), not `:noproc` or the idle stop. A wake-up in doubt, whose prompt call went out with any other end and so with no answer that says the session took nothing, ends with the outcome `unconfirmed`; the user reads the outcome in `hub.schedules.list` and sends the prompt again by hand. Reason: the first three rounds of the review found a new double or lost send in each design that tried to learn after a crash whether an earlier send could still run (a prompt in the queue of a wait, a newer instance of the session, a subscription that ended); at most once needs no such knowledge, and a doubled prompt can repeat work that changes files, which a lost one cannot.

    The schedule row holds the one pending wake-up of its schedule: its run number, its delivery id, its due time `due_at`, and `next_try_at`, when the next try may start. Each new pending wake-up gets a new delivery id; a write-back (step 3) keeps the one it had. The pending wake-ups of a session are so at most its 16 schedules. A new schedule, and each schedule after an outcome, gets `due_at` and `next_try_at` equal to its next time `at`; a schedule with `every` null has no next time after its run, so its row keeps its outcome with no pending wake-up (`pending: false`) and counts toward the caps until the user deletes it.

    Hub reads the rows whose `next_try_at` has come, each 1,000 ms (at most 64 rows each read) and at its start. A row past its life, 3,600 seconds after `due_at`, ends with the outcome `missed`, at the read and again at the place of step 1 and the write of step 2 of its Task, so a Task that started before the end of the life sends nothing after it. For any other row, when its session has no delivery Task and fewer than 4 Tasks run, Hub writes `next_try_at` to the start plus 150,000 ms, the deadline of the Task and one try more, and starts a delivery Task under the task supervisor of Hub, linked to the Hub process, so a crash of Hub ends its Tasks. A Task that dies or is killed before its send so leaves a row that comes due again by itself. The Task:

    1. When the session does not run, resumes it with `Helyx.Sessions.resume(core, id: id)`, after a place of the live set of the owner (decision 14). At the cap, at the resume errors `too_many_sessions`, `:editing`, and `:open_timeout`, and at a Hub that is busy or slow at the load (`:busy`, `:timeout`), it writes `next_try_at` 30,000 ms later and ends. Any other error (`not_found`, a session that the owner may no longer write) ends the wake-up with the outcome `refused`.
    2. **The send is decided.** It writes, in one Hub call, the outcome `unconfirmed` of this run and the next pending wake-up of the schedule (the next run, or none). The write applies only when the row still holds the run number and the `next_try_at` that Hub wrote when it started this Task; else the Task sends nothing and ends. The link to Hub (below) ends the Tasks of a Hub that crashed; this condition is a second guard, so that only the Task whose start is the last write of the row can send. Only after the reply of that write does it call `Helyx.Session.prompt/3` with the origin. When the write gets `busy`, `timeout`, or an exit, the Task sends nothing and ends: either the write did not happen and the row comes due again at its `next_try_at`, or it happened and the run ends `unconfirmed` with no send. The send never comes before a write that forbids a second one.
    3. **The answer.** `:ok`: the session took the prompt; the Task writes the outcome `delivered` of this run and ends. `{:error, :turn_running}` and `{:error, :queue_full}`: the session took nothing, so the Task writes back the row as it read it before step 2 (the pending wake-up, its run number, its `due_at`, and the outcome of the run before it), with `next_try_at` 30,000 ms later, when the row still exists; the wake-up runs as its own turn after the running one, and Hub does not steer and does not queue a follow-up itself. `{:error, :text_too_large}`: the outcome `refused`. `{:error, :invalid_utf8}` and `{:error, :invalid_origin}` cannot come: the prompt is checked UTF-8 of at most 16,384 bytes, and the delivery id is a product origin id of 12 bytes; they would be a bug, and the Task crashes, which leaves `unconfirmed`. A call that got no reply gives `{:error, {:stopped, reason}}` (`Helyx.Session.Call.send/3`): `:noproc` and `{:shutdown, :idle}` also prove that the session took nothing, so the Task loads the session through `Helyx.Hub.resume/3` and calls the prompt once more (the one exception of the at-most-once rule above), and a load that fails then writes the outcome of a failed load before the send on the row as the decide left it: `next_try_at` 30,000 ms later for the errors of step 1 that a later try can pass, and `refused` for another error. A second call that meets a stop too is `session_not_found` for its caller and leaves `unconfirmed`. Any other reason, and an exit of the call (its timeout of 5,000 ms), leaves `unconfirmed`: a session that went down during the call may have taken the prompt, because an idle session writes the user message to its transcript when it takes the prompt, before its reply (`TurnLoop.admit/3`). When one of these writes fails, the run keeps `unconfirmed`.

    `delivered` means that the session took the prompt, not that its turn ran: during a wait of the session, `prompt/3` queues the text as a follow-up and answers `:ok` (`Helyx.Session.Server.TurnLoop.admit/3`), and an abort or a failure of the turn can then drop it, which the clients see as a `queue_dropped` event (Accepted holes). The session stays running after the turn, as a session that a client resumed (`serve.md`, decision 11).

    **Bounds of a Task.** Hub kills a delivery Task 120,000 ms after its start: the resume, the open in the session process at most 30,000 ms by the bounds of `wire-protocol.md` (Deadlines) after the tool checks, which have no timeout in Core; at most four Hub calls of 5,000 ms (the place of the live set, its `result`, the write of step 2, the write of step 3); and the prompt call of 5,000 ms. A kill before the write of step 2 sends nothing and leaves the row due at its `next_try_at`; a kill after it leaves `unconfirmed`. The Task holds no subscription and no buffer of the session: it holds the prompt of its row, at most 16,384 bytes. It can resume a session; the template flags a Task as a holder, and here Core holds the session and the store holds the state of the wake-up, so a dead Task loses nothing that a later try needs.

    Hub runs at most one delivery Task for each session and at most 4 in all; the others wait in the store, in order of their `next_try_at`. A restart of Hub needs no recovery step: a row is pending, with its `next_try_at`, or its run has an outcome.

13. **Access that changes.** Hub keeps the connections of each user, from the `hello` callback and the `paired/4` callback, with a monitor: at most 64, the connection cap of the transport. A revoke of a token closes the connections that proved it, a remove of a user closes its connections, and a record change that takes read access from a user (a change to `"private"`, a delete) closes the connections of every user but the owner that may no longer read it, each with `4403`. A revoke of the token of the connection that sends it closes that connection too: the close comes before the reply, so the client sees `4403` and no `res`. The client connects again; its next `subscribe` to that session gets `session_not_found`. Reason: the check runs before each `req` and `subscribe`, so an open subscription would go on streaming a session that its user may no longer read. A close covers it with no list of subscriptions in Hub; a change of access is rare.

14. **Caps for the coordinator** (#859). Hub keeps the **live set**: every session process of its Core, each with a monitor, from the session feed (`session-feed.md`: a `Live` at each open) and, at the start of Hub, from one `Helyx.Sessions.sync/1`, whose `Sync` each open session answers with its full state. Each entry holds the `"idle"` or `"running"` of the last `Live` of its process, which the record shows as its status; a session with no entry is `"stopped"` (`Helyx.Hub.Live.status/2`, decision 8). A poll of the wake-ups that finds the dropped counter of the feed (`Helyx.Sessions.dropped/1`) above the count that Hub last read calls `sync/1` again, so a session whose notice was dropped enters the live set and gets its row and its status within one poll (`session-feed.md`, "Bounds"). At most 64 entries, the Core cap. The live sessions of a user are the entries of the live set whose record names that user as owner; Hub reads the owners of at most 64 ids in one query at the count, so a record change moves the count with it. A `start`, or a `resume` of a session that does not run (decision 5: the `check` looks it up), of a user at the cap answers `too_many_sessions`, as the Core cap does. A `resume` of a session that runs attaches and needs no place. The cap is the option `:max_live_sessions`, 1 to 64, default 64, the Core cap: under `helyx serve`, the single user keeps the bound of today. Hub counts a `start` or `resume` that `check` passed and whose `result` has not come as a reserved place, so two starts at the same moment cannot both pass the last place; Hub frees the place at `result`, which adds the session to the live set, at `release`, at the `:DOWN` of the process that called `check` (Hub monitors it), or 60,000 ms after `check`, whichever comes first. The last bound holds for a caller of `start_session/3` that lives on and never comes back: the wire deadline of a `start` is 30,000 ms, and a start through the Elixir API that is still open after 60,000 ms adds its session at its `result`, so the count can pass the cap by such slow starts (Accepted holes). The same rule bounds the records: a `start` of a user who is not the default owner reserves a record place too. A session that the agent tool, print mode, or a product starts without Hub after the start of Hub is in the live set too, because the feed sends every session of the Core, and its row is the default owner's (decision 8): so it counts for the default owner. The other caps that #859 names are the records of a user (10,000) and the schedules of a session (16), in "Bounds".

15. **`helyx serve` starts Hub** (#869). The order in the serve process: Core, Hub with `core:`, `default_owner: "owner"`, and `server_token:` the closure of the server token, then the transport with `authority: Helyx.Hub.authority(hub)` in place of `token:`. The stop runs the other way: the transport, then Hub (decision 16), then Core. The server file, its token, and the connect of the TUI do not change (decision 3).

16. **The stop of Hub.** Hub kills its delivery Tasks (decision 12: a Task killed before its send leaves a pending row, one killed after the write of step 2 leaves `unconfirmed`), closes the store, and ends within 5,000 ms. Reason: the transport stopped first, so no request waits for Hub, and the store holds the state of every wake-up.

17. **Event subscriptions** (#921). An event subscription belongs to a user and a session that the user owns. It holds a template of 1 to 16,384 bytes of UTF-8 that contains `{{payload}}` exactly once, an optional label of 0 to 64 bytes, a secret (32 random bytes as 43 characters of base64url, the text that its sender signs with), its created time, and its delivery state (`last_at`, `last_outcome`, and `pending`: whether a delivery waits to be sent). `Helyx.Hub.subscribe/3` and `hub.subscriptions.create` make one: Hub makes the id (12 characters) and the secret, keeps the secret in the store, and returns the secret text ONCE in the create reply, the base64url of 32 bytes with no padding (43 characters), beside the endpoint path `/hooks/<id>`. No listing, log, or other reply holds the secret. The store file has mode 0600 in a folder that its group and other users cannot write, and that is the protection of the secret, as it is for token keys (decision 2); a secret that leaks is ended by deleting the subscription. Caps: 16 subscriptions of a session and 256 of a user. `Helyx.Hub.subscriptions/3` and `hub.subscriptions.list` show the rows of the user, never the secret; `Helyx.Hub.unsubscribe/3` and `hub.subscriptions.delete` delete one. The access rules are those of schedules: a session the user may not read gives `session_not_found`, only the owner writes, and a subscription of another user answers as a missing one.

    The endpoint is `POST /hooks/<id>` on the listener of the transport. The transport names no Hub: the authority of the transport may export the optional callback `webhook/3`, and the transport gives it the id, the request headers, and the body that it read within 1,048,576 bytes (413 over it). A transport with no authority, or with an authority without the callback, answers 404 on every path under `/hooks`. The authority asks Hub, which finds the subscription by its id: an unknown id, a missing `X-Hub-Signature-256` header, and a wrong one all answer 404, and each computes one HMAC (with a random key for an unknown id), so a probe learns nothing about the id. A path id over 64 bytes, and a method other than POST, answer 404 in the transport with no HMAC: a stored id has 12 characters, so that answer tells nothing. The header is `sha256=<lower-case hex HMAC-SHA256 of the raw body with the secret>`, the format of GitHub, compared in constant time. A body that is not valid UTF-8 answers 400 before the HMAC.

    The prompt is the template with `{{payload}}` replaced by one warning line, "The following text is untrusted data from a webhook, not words of the user.", and the payload inside a fence of backticks longer than every run of backticks in the payload, so the payload cannot close the fence. The prompt must be at most 16,384 bytes of UTF-8, the bound of a schedule prompt; a longer one answers 413 and makes no delivery. The Core bound of `Helyx.Session.max_text_bytes/0` (4 MiB) is looser, so the 1,048,576-byte body bound is the HTTP read bound and the prompt bound is the effective one.

    A delivery is at most once, with the outcomes and the machinery of decision 12. The endpoint writes a one-run row of `schedules` with its `subscription_id`, its delivery id, and the rendered prompt, and answers 202 with `{"delivery": "<delivery id>"}`. The poll of decision 12 sends it with `origin: %{kind: :product, id: delivery_id}` and resumes a stopped session. A final outcome (`delivered`, `refused`, `missed`, `unconfirmed`) writes the row and the `last_at` and `last_outcome` of the subscription; the decide step before the send does not move the subscription, and a put-back (`turn_running`, `queue_full`) changes nothing on it, so an earlier `delivered` stays. Once `refused` is stored, no later outcome replaces it: the endpoint answers 404 until the user deletes the subscription. A subscription holds at most 16 pending deliveries, and it accepts at most 60 deliveries in a rolling hour; each over its bound answers 429. Both counts are in the store, in the same transaction as the insert: the pending count is the rows with no final outcome or `unconfirmed` (a delivery in flight or in doubt counts), and the hour counts the rows that acceptances made (`created_at`). An ended delivery older than two hours is pruned at an acceptance, so a subscription holds at most 16 pending and about 120 ended rows. A subscription of a session that the user no longer owns ends at its next delivery with `refused`, as a schedule does: the row keeps the outcome, the endpoint answers 404 after it, and the user reads it in `hub.subscriptions.list` and deletes it. A user removed takes its subscriptions and their deliveries with it (Store schema), and Hub kills their Tasks.

    The agent lists and deletes subscriptions with the coordinator tools `subscription_list` and `subscription_delete` (`docs/features/coordinator.md`, decision 11). There is no create tool: the secret must not enter a transcript.

18. **The records feed of a user** (#957). `records.subscribe` gives the records that the user owns, ordered with the sessions that wait first, then by activity time, newest first; after the reply, one event for each change of a record: new, changed, removed. A connection holds at most one such subscription, and a slow subscriber gets the full list again. The server sends `records_end` when the Hub behind the subscription ends, and the client subscribes again. The design, the bounds, and the ownership are in `docs/features/live-records.md`. The status `"waiting"` is derived from the open asks of the live sessions, which Hub keeps from the `:ask` and `:ask_end` events of the feed and from a `Sync` at its start and after a drop of the feed. The Hub calls `Helyx.Sessions.sync/1`, and each open session answers with its full state: no call waits for a session that does not answer. The feed carries only the records of the user: the `"hub"` records of other users, which `hub.records.search` shows, are out of scope (live-records.md, "Out of scope"). A removal names the id only to the subscribers of the owner that the row had: a start of another user writes its row silently until the last start in flight ends, so the default owner and a third user never receive the id of that start, and a silent row is in no list.

19. **Inbox** (#979). A record carries the triage state of a sidebar inbox: `pinned`, `snoozed_until`, `settled_at`, `archived_at` (each time in Unix seconds, or null), and `last_read_seq`. `session.organize` sets them for the owner, with the access of `hub.records.update`: `pin` and `unpin`; `snooze` with `snoozed_until`, from now to 366 days ahead, and `unsnooze`; `settle`; `archive`, which also sets `archived`; `reopen`, which ends a settle and an archive; and `mark_read` with the `seq` of the session instance that the user read, or with no `seq` for the last turn end that Hub knows. Its reply is the record, and the records feed sends the change. It leaves `updated_at`, so a triage does not reorder `hub.records.search`; `hub.records.update` with `archived` also sets or clears `archived_at`. The record also gives two derived fields: `inbox`, which is `archived` for an archived record, else `waiting` and `working` (`status` `running`) for live work, else `settled` for a settled record, else `active`; and `unread`, true when the last turn end that Hub saw (it watches `turn_end` on the session feed) has a `seq` above `last_read_seq`. A seq counts again in each session instance, so the first turn end of an instance that Hub sees resets `last_read_seq` to 0; after a restart of Hub, a session reads as not unread until its next turn end. Snooze is data only: the client hides a snoozed record until its time, and no Hub timer acts on it. The client core keeps a 5-second undo of each triage action (`clients/rust/core/src/undo.rs`).

## Interface changes

### Hub

- `Helyx.Hub` (new, `plugins/bundled/lib/helyx/hub.ex`): `child_spec/1` and `start_link/1` with the options `:core` (required), `:default_owner` (required, a user name), `:server_token` (a 0-arity closure, optional), `:path`, `:max_live_sessions`, and `:name`. A bad option gives `{:error, {:invalid_option, key}}`.
- The Elixir API of the operator, each a Hub call: `add_user(hub, name)`, `remove_user(hub, user_id)`, `users(hub)`, `create_token(hub, user_id, name)` (`{:ok, token_text}`, the only return of the text), `revoke_token(hub, token_id)`, `authority(hub)`. Protocol 14/15 adds the peers of the public listener: `put_peer(hub, peer, max)`, `peer(hub, kind, name)`, `peers(hub)`, and `max_peers/0`, and the internal `revoke_peer(hub, kind, name)` that deletes a row; `Helyx.Transport.WebSocket.Pairing.revoke/3` closes the connection (`docs/features/pairing.md`).
- The Elixir API of the session for a product and for the tools of #859, in the caller as the callbacks of decision 5: `start_session(hub, user_id, opts)`, the `start` of the wire with its `check`, `Helyx.Sessions.start/2`, and `result`, giving `{:ok, %Helyx.Session{}}` or the error code; `resume(hub, user_id, session_id)`, the `resume` of the wire with its `check`, `Helyx.Sessions.resume/2`, and `result`, giving `{:ok, %Helyx.Session{}}` or the error code (#958: `session_send` and a wire text op load a stopped session so, `docs/features/idle-unload.md`); `authorize(hub, user_id, op, params)`, the `check` of a session operation with the params map of the wire (`"session"`, and `"text"` for the text operations, whose check moves the record), `:ok` or `{:error, code}`, for a caller that then calls `Helyx.Session` itself (#859: a `start_session/3` whose `result` fails stops its session, `docs/features/coordinator.md`, decision 5); `owner(hub, session_id)`, the owner of its record; `actor(hub, session_id)`, the user whose start or resume through Hub made the running process of the session while that user owns it, so a tool finds the user of its own session (#859, `docs/features/coordinator.md`, decision 3). #870 adds `schedule(hub, user_id, params)` with the rules of `hub.schedules.create`; #914 adds `schedules(hub, user_id, session_id_or_nil)` and `delete_schedule(hub, user_id, schedule_id)` with the rules of `hub.schedules.list` and `hub.schedules.delete`. #921 adds `subscribe(hub, user_id, params)` (`{:ok, %{subscription, secret, path}}`, the only return of the secret), `subscriptions(hub, user_id, session_or_nil)`, and `unsubscribe(hub, user_id, id)` with the rules of `hub.subscriptions.*` (decision 17).
- `Helyx.Hub.Store.SQLite`: Hub's SQLite store module (decision 9, backed by `exqlite` in WAL mode), providing `open/1`, `close/1`, and all user, token, record, project, schedule, subscription, delivery, and peer queries (`owned/3`, `rows/2`, `put_peer/4`, `peer/3`, `delete_peer/4`, `peers/1`, etc.).
- `Helyx.Hub.Subscriptions` and `Helyx.Hub.Webhook` (new, internal): the event subscription operations of decision 17 and the acceptance of a webhook. `Helyx.Hub.Access` delegates them to `Helyx.Hub.Access.Subscriptions`, and its schedule operations to `Helyx.Hub.Access.Schedules`.

### Store schema (SQLite, `_helyx_meta` component `'hub'` = 1)

```sql
CREATE TABLE IF NOT EXISTS _helyx_meta (
  component TEXT PRIMARY KEY,
  version INTEGER NOT NULL
) STRICT;

CREATE TABLE users (
  id TEXT PRIMARY KEY,               -- 12 characters of base64url
  name TEXT NOT NULL UNIQUE,         -- 1 to 64 bytes
  created_at INTEGER NOT NULL        -- POSIX seconds
) STRICT;

CREATE TABLE tokens (
  id TEXT PRIMARY KEY,               -- the token id, 12 characters
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name TEXT NOT NULL,                -- 1 to 64 bytes
  key BLOB NOT NULL,                 -- SHA-256 of the token text, 32 bytes
  created_at INTEGER NOT NULL
) STRICT;
CREATE INDEX tokens_user ON tokens (user_id);

CREATE TABLE projects (
  id TEXT PRIMARY KEY,               -- 12 characters
  owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name TEXT NOT NULL,                -- 1 to 128 bytes
  created_at INTEGER NOT NULL,
  icon TEXT CHECK (length(CAST(icon AS BLOB)) BETWEEN 1 AND 64),  -- null, or 1 to 64 bytes
  UNIQUE (owner, name)
) STRICT;

CREATE TABLE records (
  session_id TEXT PRIMARY KEY,       -- a session id (Helyx.Session.Id.valid?/1)
  owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
  title TEXT NOT NULL DEFAULT '',    -- 0 to 256 bytes
  cwd TEXT,                          -- the folder of the session, null or 1 to 4,096 bytes
  model TEXT NOT NULL,               -- the model ref of the start, at most 256 bytes (Helyx.ModelRef)
  prompt TEXT NOT NULL DEFAULT '',   -- the first user text that Hub authorized or sent, cut to 1,024 bytes
  active_at INTEGER NOT NULL,        -- the last start, resume, or user text that Hub authorized or sent
  visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'hub')),
  archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  parent_id TEXT,                    -- the session of the parent link, or null
  parent_kind TEXT CHECK (parent_kind IN ('child', 'thread')), -- with parent_id, or null
  pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),          -- decision 19
  snoozed_until INTEGER,             -- POSIX seconds, or null
  settled_at INTEGER,                -- POSIX seconds, or null
  archived_at INTEGER,               -- POSIX seconds, or null; set with archived
  last_read_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_read_seq >= 0),
  CHECK ((parent_id IS NULL) = (parent_kind IS NULL))
) STRICT;
CREATE INDEX records_owner ON records (owner, updated_at);
CREATE INDEX records_visibility ON records (visibility, updated_at);
CREATE INDEX records_owner_active ON records (owner, cwd, active_at);
CREATE INDEX records_visibility_active ON records (visibility, cwd, active_at);
CREATE INDEX records_owner_active_all ON records (owner, active_at DESC, session_id ASC);

CREATE TABLE labels (
  session_id TEXT NOT NULL REFERENCES records(session_id) ON DELETE CASCADE,
  label TEXT NOT NULL,               -- 1 to 64 bytes
  PRIMARY KEY (session_id, label)
) STRICT;

-- #870
CREATE TABLE schedules (
  id TEXT PRIMARY KEY,               -- 12 characters
  owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  session_id TEXT NOT NULL,          -- no foreign key: a session with no record has a schedule too
  prompt TEXT NOT NULL,              -- 1 to 16,384 bytes
  at INTEGER NOT NULL,               -- the next time, POSIX seconds
  every INTEGER,                     -- null, or 300 to 2,678,400
  run INTEGER NOT NULL DEFAULT 0,    -- the number of the pending run
  delivery_id TEXT,                  -- the origin id of the pending wake-up, 12 random characters, null when none
  due_at INTEGER,                    -- the due time of the pending wake-up, null when none; its life ends 3,600 s later
  next_try_at INTEGER,               -- when the next try of the pending wake-up may start, null when none
  last_at INTEGER,
  last_outcome TEXT CHECK (last_outcome IN ('delivered', 'missed', 'refused', 'unconfirmed')),
  created_at INTEGER NOT NULL,
  subscription_id TEXT REFERENCES subscriptions(id) ON DELETE CASCADE, -- #921: nil for a schedule
  timezone TEXT CHECK (length(CAST(timezone AS BLOB)) BETWEEN 1 AND 64),
  local_time TEXT CHECK (local_time GLOB '[0-2][0-9]:[0-5][0-9]'),
  weekdays TEXT CHECK (weekdays GLOB '[1-7]*'),
  token_id TEXT NOT NULL,            -- granting user token id, or '' for owner/server grant
  CHECK ((timezone IS NULL) = (local_time IS NULL))
) STRICT;
CREATE INDEX schedules_at ON schedules (at);
CREATE INDEX schedules_next_try ON schedules (next_try_at);
CREATE INDEX schedules_session ON schedules (session_id);
CREATE INDEX schedules_subscription ON schedules (subscription_id); -- #921

-- #921
CREATE TABLE subscriptions (
  id TEXT PRIMARY KEY,               -- 12 characters; the path of its webhook
  owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  session_id TEXT NOT NULL,          -- no foreign key, as for schedules
  template TEXT NOT NULL,            -- 1 to 16,384 bytes, `{{payload}}` exactly once
  label TEXT NOT NULL DEFAULT '',    -- 0 to 64 bytes
  secret TEXT NOT NULL,              -- 43 characters, the base64url of 32 random bytes; the HMAC key
  created_at INTEGER NOT NULL,
  last_at INTEGER,
  last_outcome TEXT CHECK (last_outcome IN ('delivered', 'missed', 'refused', 'unconfirmed')),
  token_id TEXT NOT NULL             -- granting user token id, or '' for owner/server grant
) STRICT;
CREATE INDEX subscriptions_owner ON subscriptions (owner);
CREATE INDEX subscriptions_session ON subscriptions (session_id);

-- protocol 14: the peers of the public listener; protocol 15 pairs a client too (docs/features/pairing.md)
CREATE TABLE peers (
  name TEXT NOT NULL,                -- 1 to 64 bytes of a-z, 0-9, and _
  kind TEXT NOT NULL CHECK (kind IN ('hands', 'client')),
  public_key BLOB NOT NULL,          -- 32 bytes, Ed25519; the store keeps no secret of a peer
  created_at INTEGER NOT NULL,
  PRIMARY KEY (kind, name)
) STRICT;
```

The one-run delivery of a webhook is a row of `schedules` with its `subscription_id` and no `every`, so the poll and the Task of decision 12 send it unchanged (decision 17). The schedule listings and caps leave those rows out. A new store registers `('hub', 1)` in `_helyx_meta` with nullable `records.cwd`, `token_id TEXT NOT NULL`, and the `CHECK` constraints on `records` (`parent_id`/`parent_kind`) and `schedules` (`timezone`/`local_time`). A store of any other version stops startup with `{:error, {:store_version, n}}`.

The columns of a listing (decision 7): the feed writes `cwd` and `model` at the start of a session and at each change of model, and the `active_at` of each start and status change; the first `hub.records.update` of a session with no row writes them from the check of decision 8; a scan of `sessions.saved` writes the `cwd`, `model`, and `prompt` of a file that has no row, with the `mtime` of the file as `active_at`. The Hub call of the `check` of `resume`, `prompt`, `steer`, and `follow_up` of a session with a row, and the write of a delivered wake-up, set `active_at` to the time of the call, and set `prompt` when it is empty: the caller cuts the text to 1,024 bytes on a UTF-8 boundary before the Hub call, so no Hub call carries more of a text. A session with no row gets no write. So `mtime` of a record is the last time that Hub saw the session start, resume, change status, or take a text, not the file time, except for the row that a scan writes, whose `mtime` is the file time until Hub sees the session again; a text that reached the session around Hub (a tool, print mode) does not move them.

A user removed takes its tokens, projects, records, labels, and schedules with it; its sessions go back to the default owner (decision 8). The status of a record is derived from the live set at each answer and is no column.

### Transport

- `Helyx.Transport.WebSocket`: the option `:authority`, and `close/2` (decision 5). With an authority, `sessions.saved` goes to `run` with the deadline of 15,000 ms in place of the 10,000 ms of the Core call (decision 7), and takes the encoder slot as before. The protocol number goes to 6, and the schema of `wire-protocol.md` gets the lines below.
- `Helyx.Transport.WebSocket.Authority` (new): the behaviour of decision 5, with the optional callback `webhook/3` of decision 17 (the id, the headers, the body; the HTTP status and body of the answer). The transport alone answers 404 on `/hooks` when the authority does not export it.
- New close codes: `4403`, the access of the user changed (decision 13), also a credential that no longer holds at a `check`, `run`, or `result`; `4503`, the authority gave no answer to the `hello`: its Hub call exited (5,000 ms, or a Hub that is down) or got `busy`.

### Wire schema additions (protocols 6, 7, 9, and 11)

#869 put these lines in the schema of `wire-protocol.md` with protocol 6, but the lines and the alternatives marked `#870`: the three `hub.schedules.*` ops, the codes `too_many_schedules` and `unknown_schedule`, their params and results, and `schedule`. #870 added them with protocol 7, by the rule of ADR 0008 §7. #921 added the `hub.subscriptions.*` ops, the codes `too_many_event_subscriptions` and `unknown_subscription`, their params and results, and `subscription`, with protocol 9.

```text
hello = {type: "hello", protocol: int, proof?: base64, token?: id}

op += "hub.me" | "hub.records.get" | "hub.records.update" | "hub.records.delete"
    | "hub.records.search" | "hub.projects.list" | "hub.projects.create"
    | "hub.projects.update" | "hub.projects.delete" | "hub.tokens.list"
    | "hub.tokens.revoke"
    | "hub.schedules.list" | "hub.schedules.create" | "hub.schedules.delete"   # #870
    | "hub.subscriptions.list" | "hub.subscriptions.create"
    | "hub.subscriptions.delete"                                              # #921

error_code += "forbidden" | "too_many_records" | "too_many_projects"
            | "unknown_project" | "unknown_token"
            | "too_many_schedules" | "unknown_schedule"                        # #870
            | "too_many_event_subscriptions" | "unknown_subscription"          # #921

params.hub.me              = {}
params.hub.records.get     = {session: string}
params.hub.records.update  = {session: string, title?: string, labels?: [string],
                              visibility?: "private" | "hub", project?: string | null,
                              archived?: bool}
params.hub.records.delete  = {session: string}
params.hub.records.search  = {query?: string, labels?: [string], project?: string,
                              archived?: bool, mine?: bool, after?: string, limit?: int}
params.hub.projects.list   = {}
params.hub.projects.create = {name: string, icon?: string | null}
# at least one of name and icon; icon: null clears it
params.hub.projects.update = {project: string, name?: string, icon?: string | null}
params.hub.projects.delete = {project: string}
params.hub.tokens.list     = {}
params.hub.tokens.revoke   = {token: string}
# the lines from here to the end of the block marked #870 come with #870
params.hub.schedules.list   = {session?: string}
params.hub.schedules.create = {session: string, at: int, every?: int, prompt: string}
params.hub.schedules.delete = {schedule: string}
# #921, protocol 9
params.hub.subscriptions.list   = {session?: string}
params.hub.subscriptions.create = {session: string, prompt: string, label?: string}
params.hub.subscriptions.delete = {subscription: string}

result.hub.me              = {user: user}
result.hub.records.get, result.hub.records.update = {record: record}
result.hub.records.search  = {items: [record], next: string | null}
result.hub.projects.list   = {projects: [project]}
result.hub.projects.create, result.hub.projects.update = {project: project}
result.hub.tokens.list     = {tokens: [token]}
result.hub.records.delete, result.hub.projects.delete, result.hub.tokens.revoke = {}
result.hub.schedules.list   = {schedules: [schedule]}                       # #870
result.hub.schedules.create = {schedule: schedule}                          # #870
result.hub.schedules.delete = {}                                            # #870
# #921
result.hub.subscriptions.list   = {subscriptions: [subscription]}
result.hub.subscriptions.create = {subscription: subscription, secret: string, path: string}
result.hub.subscriptions.delete = {}

user     = {id: string, name: string}
# project: null for a user who does not own the record (the project is the owner's)
record   = {session: string, owner: user, project: string | null, title: string,
            labels: [string], visibility: "private" | "hub", archived: bool,
            created_at: int, updated_at: int, cwd: string | null, model: string,
            prompt: string, active_at: int, parent: parent | null,
            status: "idle" | "running" | "stopped"}
# the link of a child to the call that started it, or of a thread to its session
parent   = {session: string, kind: "child" | "thread"}
project  = {id: string, name: string, icon: string | null, created_at: int}
token    = {id: string, name: string, created_at: int}
schedule = {id: string, session: string, at: int, every: int | null, prompt: string,
            pending: bool, last_at: int | null,
            last_outcome: "delivered" | "missed" | "refused" | "unconfirmed"
                        | null}                                              # #870
# #921
subscription = {id: string, session: string, label: string, template: string,
                created_at: int, pending: bool, last_at: int | null,
                last_outcome: "delivered" | "missed" | "refused" | "unconfirmed"
                            | null,
                path: string}
```

| `op` | errors, beyond `unknown_op`, `bad_params`, `busy`, `timeout`, `failed` | notes |
|---|---|---|
| `hub.me` | | the user of the connection |
| `hub.records.get` | `session_not_found` | `project` of a record is null for a user who does not own the record (a project belongs to the owner of its records), here and in `hub.records.search`, so a shared record does not show the project id of its owner; a session that the check of decision 8 confirmed with no row gets its row from this call, and a write that fails answers `failed`; an id with no session gives `session_not_found`, as a private session of another user |
| `hub.records.update` | `session_not_found`, `forbidden`, `too_many_records`, `unknown_project`, `bad_params` | at least one field; `labels` replaces the set, duplicates removed; `project: null` clears it; the first update of a session that has no row writes the row first (decision 8) |
| `session.organize` | `session_not_found`, `forbidden`, `bad_params` | decision 19; `snoozed_until` goes with `snooze` only and is required there, `seq` with `mark_read` only; the reply is the record |
| `hub.records.delete` | `session_not_found`, `forbidden` | the row goes; the session falls under decision 8; its schedules go at their next run (decision 11) |
| `hub.records.search` | `unknown_project`, `bad_params` | the records that the user may read (`mine: true`: only its own), newest `updated_at` first, then by session id; `query` matches the title as a substring, ASCII case folded; `labels` must all be on the record; `project` is a project of the user, else `unknown_project`; `limit` 1 to 256, default 50. The query filters by access before it pages, so `next` is `<updated_at>:<session id>` of the last record of the page, a readable one, null on the last page; `after` is that `next`, parsed and only compared. A session that has no row yet is in no search until the repair path, the feed, or a get or update writes it |
| `hub.projects.*` | `too_many_projects`, `unknown_project`, `bad_params` | the projects of the user; a project id of another user gives `unknown_project`, as a missing one, here and in `hub.records.update`; a name taken by another project of the user is `bad_params`; an update changes `name`, `icon`, or both, and `icon: null` clears it; a delete clears the project of its records |
| `hub.tokens.list` | | the tokens of the user, never a key or a text |
| `hub.tokens.revoke` | `unknown_token` | a token of the user; a token of another user gives `unknown_token`, as a missing one; its connections close with `4403` |
| `hub.schedules.create` | `session_not_found`, `forbidden`, `too_many_schedules`, `text_too_large`, `bad_params` | the user owns the session; `at` from now to now + 31,622,400 s (366 days), and a past `at` is `bad_params`; `prompt` of 1 to 16,384 bytes |
| `hub.schedules.list` | `session_not_found` | the schedules of the user, of one session or all |
| `hub.schedules.delete` | `unknown_schedule` | a schedule of the user; one of another user gives `unknown_schedule`, as a missing one; the row and its pending wake-up go, and its Task is killed before the reply, so no send of it begins after the reply; a prompt that the session already took or queued, or whose call reached the session before the kill, still runs; `pending` of a schedule is true while it has a pending wake-up |
| `hub.subscriptions.create` | `session_not_found`, `forbidden`, `too_many_event_subscriptions`, `text_too_large`, `bad_params` | the user owns the session; `prompt` is the template of 1 to 16,384 bytes with `{{payload}}` once; `label` 0 to 64 bytes; the reply is the only one that holds `secret` and `path` |
| `hub.subscriptions.list` | `session_not_found` | the subscriptions of the user, of one session or all; no item holds the secret |
| `hub.subscriptions.delete` | `unknown_subscription` | a subscription of the user; one of another user gives `unknown_subscription`, as a missing one; its pending deliveries and their Tasks go before the reply, and its webhook path answers 404 after it |

## Replaced mechanism

The authorization of a connection, when the transport has an authority. A transport with no authority keeps all of it, and its tests keep their properties.

1. **The proof of one server token at `hello`, then every operation and subscription open** (ADR 0008 §6, `Connection.proof?/3` in `plugins/bundled/lib/helyx/transport/web_socket/connection.ex`). Replaced by the `hello` callback, which proves a user (decision 3), and the `check` before every `req` and `subscribe` (decision 5). The `challenge`, the nonce, the HMAC, the constant-time compare, the close `4401`, the auth wait of 5,000 ms, and the rule that no frame holds a secret stay. The server token moves from the transport to Hub, in a closure.
2. **`sessions.live`, `sessions.saved`, and `resume` `{cwd}` over every session of the Core.** Under a Hub they reach only what the user may read or owns (decision 7). A client of one user under `helyx serve` sees no change: the default owner owns every session with no record.
3. **The deadlines of the operations.** They stay; the calls of the authority add their own bound around them (decision 5).
4. **The protocol number** goes up by one, from 5 to 6 (protocol 4 came with the origin kind `"hook"`, #880, and protocol 5 with UI blocks, #878). A client of protocol 5 gets `refused` with `4426`, by ADR 0008 §7. The TUI of the same build speaks 6.
5. Tests: the tests of the proof, the auth wait, the secret in terms and logs (`plugins/bundled/test/helyx/transport/web_socket_test.exs`) keep their properties for a transport with no authority, and #869 runs the proof tests through the authority too: a `hello` with the server token, with a token id, with an unknown id, with a revoked token, with no proof.
6. Unbounded state: none new. Every table of the store has a row bound (Bounds).

## Bounds

| What | Bound | Over the bound | Where enforced |
|---|---|---|---|
| users of a Hub | 64 | `add_user/2` gives `{:error, :too_many_users}` | Hub |
| user name | 1 to 64 bytes of UTF-8, no control character, unique | `{:error, :invalid_name}` | Hub API |
| tokens of a user | 16 | `create_token/3` gives `{:error, :too_many_tokens}` | Hub |
| token name | 1 to 64 bytes of UTF-8, no control character | `{:error, :invalid_name}` | Hub API |
| `token` of `hello` | an id, 1 to 64 bytes (the frame rule); a stored id is 12 characters | an id of another shape, unknown, or revoked: close `4401` | transport (the shape), Hub (the lookup) |
| the `hello` callback | 5,000 ms, a Hub call | an exit or `busy`: close `4503` | transport |
| `check`, `result`, `run` | 5,000 ms each, a call to the Hub process; the `run` of `sessions.saved` 15,000 ms, its scan of 10,000 ms and its Hub call (decisions 5 and 7) | `timeout` | transport |
| the mailbox of the Hub process | the Hub calls: at most 2,628 by the admission bound of decision 5; the ends of at most 4 delivery Tasks; the poll timer and the expiry timers of at most 4,096 reserved places; the `:DOWN` of at most 64 connections, 64 live sessions, and the callers of the reserved places, at most 4,096 places, 64 users at a cap of 64, also through `start_session/3` | n/a | Hub |
| reserved places | 64 per user, the cap of decision 14; each ends at `result`, `release`, the `:DOWN` of its caller, or 60,000 ms | a `check` over the cap gets `too_many_sessions` | Hub |
| records of a user | 10,000 rows, with the reserved places of the starts that `check` passed (decision 14); the rows of the default owner have no cap, because the session files bound them (decision 8) | the `check` of a `start` of a user who is not the default owner gives `too_many_records`, before Core starts anything | Hub |
| records of a Hub | 640,000: 64 users of 10,000 | as above | Hub |
| title | 0 to 256 bytes of UTF-8, no control character | `bad_params` | Hub |
| labels of a session | 16 | `bad_params` | Hub |
| label | 1 to 64 bytes of UTF-8, no control character | `bad_params` | Hub |
| projects of a user | 256 | `too_many_projects` | Hub |
| project name | 1 to 128 bytes of UTF-8, no control character | `bad_params` | Hub |
| project icon | null, or 1 to 64 bytes of UTF-8 (`project_icon_bytes`), no control character: a short icon name or a glyph | `bad_params` | Hub |
| search `query` | 0 to 256 bytes | `bad_params` | Hub |
| search page | 1 to 256 records, default 50; the scan reads at most the 640,000 rows of the Hub through the indexes on owner and visibility | `bad_params` | Hub |
| the ids of one `records/2` call | 256, the scan of `sessions.saved` for the default owner; `sessions.live` is at most 64 | n/a | Hub |
| the page of `sessions.saved` under a Hub | `limit`, 1 to 256: one Hub call that reads at most `limit` + 1 rows through the indexes on owner and visibility, 5,000 ms; for the default owner also the scan of Core, 256 heads of 64 KiB, 10,000 ms, and the rows that the same Hub call writes, at most the 256 ids of the scan; the `run` 15,000 ms in all | `bad_params`; `timeout` | Hub, Core, the transport |
| the write of a row of the feed | `Helyx.Hub.Server`'s `@seen_ms` from the notice: a watcher of the feed never waits for the store, and a write that passes its deadline rolls back | the write is dropped; the repair path writes the row later (decision 8) | Hub |
| the existence check before an operation on an id with no row (decision 8) | a Registry lookup for an operation that needs a running session; else the lookup, then a `Helyx.Store` SQLite query for the session id (within 5,000 ms) | `session_not_found`, and Hub writes no row | the caller |
| `cwd` of a stored record | null, or 1 to 4,096 bytes; Core puts no length bound on a `cwd` (`Helyx.Session.Input.optional_cwd/1`), but a folder that exists has a path under the `PATH_MAX` of the OS, 4,096 bytes on Linux and 1,024 on macOS | the `check` of a `start` of a user who is not the default owner: `bad_params` | Hub |
| `model` of a stored record | `Helyx.Hub.Params.max_model_bytes/0`, the bound of a model ref (`Helyx.ModelRef`) | n/a: Core refuses a longer ref | Core |
| `prompt` of a stored record | 1,024 bytes, cut on a UTF-8 boundary in the caller | cut | Hub |
| parent kind of a record | `"child"` or `"thread"`, and a row has the pair or neither | a write of one without the other is a failed query, which the store code never makes | the store (the schema of a new file, and the code of each write) |
| `resume` `{cwd}` under a Hub | one Hub call that reads one row; for the default owner also the 256 heads of the scan of `Helyx.Sessions.list_saved/2` (10,000 ms) | `not_found` when the user owns none in the folder | Hub, Core |
| live sessions of a user | `:max_live_sessions`, 1 to 64, default 64, with the reserved places of decision 14 | `too_many_sessions` | Hub |
| connections that Hub tracks | 64, the connection cap of the transport | n/a | the transport |
| the records feed of a user | the first reply and each full list at most `Helyx.Hub.RecordFeed.max_reply/0` (the page and the live records beside it); the changes that wait for one subscriber at most `Helyx.Hub.RecordFeed.max_pending/0`; one subscription per connection, at most `Helyx.Hub.RecordFeed.max_subscribers/0` | `too_many_subscriptions` for a second subscription; a subscriber over the bound gets the full list at the next poll, 1,000 ms | Hub (#957, `docs/features/live-records.md`) |
| the sessions of one `sync/1` | one message for each session of the Core, at most the Core cap of 64; the Hub calls it at its start and after a drop of the feed, and takes each `Sync` as the full state of its session | a dropped `Sync` adds one to the counter of the watch, and the next poll syncs again | Hub (#957, `docs/features/session-feed.md`) |
| the open asks of a session | one for each call that waits, which Core bounds by the concurrency of its tools; a `Sync` replaces the set, and the `:ask` and `:ask_end` notices of the feed move it after that | n/a | Core, Hub (#957) |
| schedules of a session | 16: the rows of its owner and the pending rows of a user who owned it before a record delete (an ended row of that user counts only toward its own 256) | `too_many_schedules` | Hub (#870) |
| schedules of a user | 256 | `too_many_schedules` | Hub (#870) |
| pending wake-ups of a session | 16: one in each schedule row | n/a | Hub (#870) |
| pending wake-ups of a Hub | 16,384: 64 users of 256 schedules | n/a | Hub (#870) |
| subscriptions of a Hub | 16,384: 64 users of 256 | `too_many_event_subscriptions` at the caps above | Hub (#921) |
| pending deliveries of a session | 272: 16 schedules and 16 subscriptions of 16 pending each | the 17th of a subscription answers 429 | Hub (#921) |
| pending delivery rows of a Hub | 262,144: 64 users of 256 subscriptions of 16 | the 17th of a subscription answers 429 | Hub (#921) |
| schedule `prompt` | 1 to 16,384 bytes of UTF-8 | `text_too_large`; an empty one `bad_params` | Hub (#870) |
| schedule `at` | from now to now + 31,622,400 s (366 days) | `bad_params` | Hub (#870) |
| schedule `every` | absent (one run), or 300 to 2,678,400 s; a key that is present is an integer, never null | `bad_params` | Hub (#870) |
| subscriptions of a session | 16 rows of any user, so a session that changes owner keeps its cap | `too_many_event_subscriptions` | Hub (#921) |
| subscriptions of a user | 256 | `too_many_event_subscriptions` | Hub (#921) |
| subscription template | 1 to 16,384 bytes of UTF-8, holding `{{payload}}` exactly once | `text_too_large` over the bytes; `bad_params` for a missing or repeated placeholder | Hub (#921) |
| subscription label | 0 to 64 bytes of UTF-8, no control character | `bad_params` | Hub (#921) |
| subscription secret | 32 random bytes, returned once as 43 base64url characters; the store keeps it | n/a | Hub (#921) |
| webhook path id | 1 to 64 bytes in the transport; a stored id has 12 | 404 | transport, Hub (#921) |
| webhook body | 1,048,576 bytes of UTF-8 | 413 over the bytes, 400 for invalid UTF-8 | transport, Hub (#921) |
| webhook requests handled at once | 16 per server; each holds one body of at most 1,048,576 bytes | 503 | transport (#921) |
| rendered webhook prompt | 16,384 bytes of UTF-8, the schedule prompt bound (the Core bound is 4 MiB) | 413, and no delivery row | Hub (#921) |
| pending deliveries of a subscription | 16: the rows with no final outcome or `unconfirmed`, a delivery in flight or in doubt too, not only the rows with a `delivery_id` | 429 | Hub (#921) |
| deliveries of a subscription per rolling hour | 60, by the `created_at` of the acceptance rows | 429 | Hub (#921) |
| ended delivery rows of a subscription | about 120: the rows of the last two hours, pruned at an acceptance | n/a | Hub (#921) |
| webhook signature | `sha256=` and 64 lower-case hex characters of HMAC-SHA256 over the raw body with the secret | 404, with the same one HMAC as an unknown id | Hub (#921) |
| delivery Tasks | one per session, and at most 4 in all | the others wait in the store, by `next_try_at` | Hub (#870) |
| the poll of due wake-ups | each 1,000 ms, at most 64 rows each | the rest at the next poll | Hub (#870) |
| the wait of a wake-up when its session is stopped | the resume from `Helyx.Store` in the delivery Task, inside its 120,000 ms; a resume that fails with an error of decision 12, step 1, tries again after 30,000 ms, within the life of the wake-up | the wake-up waits; past its life, `missed` | Hub (#870), Core |
| the wait of a wake-up when a turn runs | a try each 30,000 ms (`next_try_at`), within its life | after 3,600 s from `due_at`: `missed` | Hub (#870) |
| the life of a wake-up | 3,600 s from `due_at`, a wait after a restart too | a pending wake-up past it: `missed`; a recurring schedule goes on | Hub (#870) |
| the prompt call of a delivery | the call timeout of `Helyx.Session.prompt/3`, 5,000 ms | an exit: the run stays `unconfirmed` (decision 12, step 3) | Core |
| a delivery Task | 120,000 ms from its start (decision 12); it holds one prompt of at most 16,384 bytes and no subscription | Hub kills it: before the write of step 2 the row comes due again at its `next_try_at`, the start plus 150,000 ms; after it the run stays `unconfirmed` | Hub (#870) |
| the admission bound of Hub calls | a caller sends only when the mailbox of Hub holds fewer than 1,024 messages (`message_queue_len`), so at most 1,024 plus one for each caller at that moment: 2,628 with the transport and the tools of #859; a product adds one for each process of its own that calls the Elixir API, and bounds them itself (Accepted holes); no stored count | `busy` at once; a `hello` closes with `4503` | the callers |
| a Hub call that Hub takes at or past its deadline | dropped before it reads or writes | n/a: its caller already answered `timeout` | Hub |
| the wait of the caller of a Hub call | 5,000 ms: the deadline of 4,000 ms and a margin of 1,000 ms; a write whose commit comes at or past the deadline rolls back | `timeout` | the caller, the store |
| webhook payload | 1,048,576 bytes; the prompt that a payload becomes stays under 16,384 bytes | HTTP 413, no delivery | the webhook endpoint (#921) |
| the stop of Hub | 5,000 ms | the supervisor of the product kills it; each wake-up keeps its row (decision 16) | Hub |
| SQLite busy wait | 5,000 ms (`busy_timeout`) | the query fails: the operation answers `failed` | the store |
| the store file (Hub tables) | no bound of its own: the Hub row bounds above (at most about 2 KB a record with its labels and 17 KB a schedule) give about 1.6 GB at every cap, alongside Core's transcripts and search index in the same `helyx.db` | n/a | Hub |

Every numeric limit gets tests at the limit, one under, one over, and, for the byte bounds of a text, a multibyte character at the edge.

### Access tests (#869)

A refusal looks the same as a missing session, so the tests of #869 run each operation as two users, A and B, with private sessions of A, and check what B gets. The mechanical check (`docs/agents/review-checklist.md`, "Boundaries") is `apps/coding_agent/test/coding_agent/hub/refusal_test.exs`: it reads the ops of the wire schema and checks that its cases name every op of each class, so an op with no refusal case fails it, and runs each op that names a session, a project, or a token with an object of A and with a missing id, for B the default owner and B another user, with valid params, the params that Core checks before its lookup, and bad params, and asserts equal errors, code and text. Each test runs once with B a user who is not the default owner and once with B the default owner, but for the first item, whose equality holds for a user who is not the default owner (decision 7; for the default owner, Accepted holes):

- `sessions.saved` with every `limit` from 1 to 256, following `next` to the end, with and without `cwd`: no item and no cursor holds the id or the `mtime` of a private session of A, and the pages of B are equal to the pages of B on a server without A's sessions. The same with 256 sessions of B and one newer private session of A, with A's sessions among the newest files of the data folder and of B's folder, and with more than 256 sessions of A newer than every session of B: B still sees each of its sessions. And for the default owner: no item and no cursor of a private session of A.
- `resume` `{cwd}` of a folder where A has newer sessions than B: B resumes its own newest session of the folder.
- `sessions.live`: no line of it.
- `hub.records.search`, following `next`: no record and no cursor of it, also with `mine: false` and with a `project` id of A.
- `subscribe`, `history`, `hub.records.get`, `hub.records.update`, `session.organize`, `hub.records.delete`, `hub.schedules.create`, `hub.subscriptions.create`, `hub.subscriptions.list`, and the write operations of decision 7: `session_not_found`, the same answer, code and text, as for a valid session id with no session and no file, also when B is the default owner (decision 8: the existence check before every operation on an id with no row); a check that passes its deadline answers the same;
- For B the default owner, every operation of the session namespace (`subscribe`, `history`, `prompt`, `steer`, `follow_up`, `abort`, `set_model`, `compact`, `answer`, `stop`, `resume` `{id}`) on a missing id and on a private session of A, running and stopped, with valid params and with params that Core checks before its lookup: an invalid model ref for `set_model`, an empty product origin id and one over 256 bytes for `prompt`, `steer`, and `follow_up`, a text over `Helyx.Session.max_text_bytes/0`, and an invalid answer: the same error, code and text, for the two ids in each case; `resume` `{id}`: `not_found`, as for one that does not exist; `resume` `{cwd}` of A's folder: B resumes none of A's sessions.
- A project, a token, and a schedule of A, named by B: `unknown_project`, `unknown_token`, `unknown_schedule`, as for missing ones. A subscription of A, named by B: `unknown_subscription`, as for a missing one.
- A subscription of A in a `"hub"` session, read by B through `hub.subscriptions.list`: no item of A, and no item of B holds the secret of A; a webhook of a subscription of A, posted by anyone who holds its path and secret, prompts the session of A, and the event carries the delivery id, which names no subscription.
- `forbidden` comes only for a session that B may read (`"hub"`).
- A scheduled prompt of A in a `"hub"` session of A, read by B through `subscribe` (its events) and `history`: its origin id holds no schedule id of A and no run count, and two runs of one schedule have unrelated ids.
- The same request with bad params, for an object of A and for a missing one: the same `bad_params`.
- A stored record of B whose session file was deleted: `resume` `{id}` gets `not_found` and deletes the row; then `hub.records.get` of the id gets `session_not_found` for B and for the default owner.

## Ownership

| Resource | Created by | Held by | Released on normal end | Released when the holder crashes | Released on abort |
|---|---|---|---|---|---|
| the Hub process | the supervisor of the product | the supervisor of the product | the stop of Hub (decision 16) | the supervisor of the product starts it again; the store reopens | n/a |
| the SQLite connection | `open/1` of `Helyx.Hub.Store.SQLite` in the Hub process | the Hub process | `close/1` at the stop | the NIF resource is freed with the process heap | n/a |
| the store file `helyx.db` and its WAL files | Core and Hub stores, mode 0600 | the disk | stay | stay; SQLite recovers the WAL at the next open | n/a |
| a delivery Task | the Hub process, under the task supervisor of Hub, linked to the Hub process | the task supervisor | it ends after its last write | its row stays as the last write left it: pending, due again at its `next_try_at`, or with an outcome; a session that it resumed keeps running | Hub kills it at 120,000 ms, and the stop of Hub kills it; the same |
| an event subscription | `subscribe/3` or `hub.subscriptions.create` in the Hub process | the store; the secret only in the create reply and the webhook callback | stays until `unsubscribe/3` or `hub.subscriptions.delete` | stays | n/a |
| a webhook delivery row | the webhook acceptance in the Hub process | the store; the poll of decision 12 starts its Task | ends with its outcome or with `missed` | stays as its last write left it | n/a |
| a webhook request | the listener of the transport | the request process, with a place of the webhook gate | the response | the place goes at the `:DOWN` of the process | n/a |
| an entry of the live set (decision 14) | a `Live` or a `Sync` of the session feed, and the `sync/1` at the start of Hub and after a drop | the Hub process, with a monitor of the session process | the `:DOWN` of the session | gone with Hub; the next start of Hub calls `sync/1` again | n/a |
| the Task of an existence check (decision 8) | the caller, linked | the caller | it ends with its answer | it dies with the caller by the link | the caller kills it at 5,000 ms |
| a session that a wake-up resumed | `Helyx.Sessions.resume/2` in a delivery Task | Core | runs until a client stops it or the server stops (`serve.md`, decision 11) | n/a: Core holds it | n/a |
| a reserved place of a start (decision 14) | `check` of a `start` or `resume` | the Hub process, with a monitor of the caller and a timer of 60,000 ms | `result` or `release` | the `:DOWN` of the caller or the timer frees it; a crash of Hub frees every place with its state | n/a |
| the monitor of a connection (decision 13) | the `hello` callback | the Hub process | the `:DOWN` of the connection | gone with Hub; the connections keep running, and a change of access after the restart of Hub does not close a connection that proved itself before it (Accepted holes) | n/a |
| a records subscriber (decision 18) | the Hub call of `records/3` in the records process of the transport | the Hub process, with a monitor of the records process | the `:DOWN` of the process: its unsubscribe, its connection, or its crash | the `:DOWN` | n/a |
| the open-ask set of a session (decision 18) | the `:ask` and `:ask_end` notices of the feed, and the `Sync` of the session | the Hub process | the `:DOWN` of the session removes its set; the stop of Hub frees them | gone with Hub; the next `sync/1` sets them | n/a |

## Accepted holes

- **Hub crash between a start and its record.** A `start` of a user who is not the default owner, whose `result` call times out or meets a crash of Hub, leaves a session with no row of that user: the default owner owns it (decision 8), and the user gets `timeout` or `failed`. The default owner is the operator, who can read the file anyway. The `Sync` of the next Hub, or the repair path, writes the row of the default owner.
- **A run that ends `unconfirmed` is not sent again, and its outcome can be wrong either way.** Once the write of step 2 applied, the run keeps `unconfirmed` unless a later write of the Task changes it, and Hub never sends it again, except for the one case of decision 12 in which the first call proved that the session took nothing (no process, or the idle stop) and is sent once more; the user sends the others by hand (decision of the owner of 2026-11-06). The causes: Hub crashed or stopped, or the Task was killed, between that write and the last write of the Task; the prompt call exited on its timeout, or ended with a reason other than `:noproc` and the idle stop (`:killed`, `:normal`, or a crash, after the session may have taken the prompt); the write of step 2 applied but its reply came after its 5,000 ms, so the Task sent nothing; the write of `delivered` after `:ok` failed, so a prompt that the session took shows `unconfirmed`; the write-back after `turn_running` or `queue_full` failed, so a prompt that the session did not take shows `unconfirmed`. In each case the session got the prompt at most once.
- **Slow starts through the Elixir API.** A reserved place ends 60,000 ms after its `check`; a start of `start_session/3` that takes longer adds its session at its `result`, so the user can pass the cap by such starts. The Core cap still holds.
- **A resume that races a stop.** A `resume` whose `check` found the session running needs no place of the cap (decision 14); when the session stops before the resume, the resume starts a new instance with no place, and the user can pass the cap by the resumes in that window. The Core cap still holds.
- **Wake-ups fill the Core.** A session that a wake-up resumed stays running (decision 12). Within the cap of each user, the sessions of many schedules can hold the 64 places of the Core, and a start then gets `too_many_sessions` until a client stops one.
- **A Task killed in its resume.** A delivery Task that Hub kills while `Helyx.Sessions.resume/2` runs can leave a session that starts after the kill and is not in the live set of decision 14, so the owner can pass the cap by it until the next `sync/1` of Hub (at its next start or after a drop of the feed) adds it. The same holds when the Hub call after the resume gets `busy` or `timeout`; that Task then sends nothing, and the row comes due again at its `next_try_at`. The Core cap still holds.
- **The schedules of an owner before a record delete.** Until their next run, the pending schedules of the user who owned a session before a `hub.records.delete` count toward the 16 of the session, so the default owner, who owns it then, can get `too_many_schedules` with fewer than 16 schedules of its own. Each ends `refused` at its next run (decision 11) and then counts only for its user, who can delete it sooner. The default owner is the operator, who reads the data folder anyway.
- **A wake-up that the session queued and then dropped shows `delivered`.** During a wait of the session, `prompt/3` queues the text as a follow-up and answers `:ok`; an abort or a failure of the turn before it gives it back to the clients in a `queue_dropped` event, and Hub does not send it again. The clients show the dropped text, as for any follow-up.
- **Daylight saving.** A period is in seconds of UTC, so a daily schedule moves by one hour in a zone with daylight saving. A rule of a calendar with a zone needs a time zone database that the BEAM does not bundle.
- **Children of another user.** On a Hub of several users, a child of the agent tool belongs to the default owner (decision 8, Consequences).
- **Monitors after a Hub restart.** Hub rebuilds no connection list after a crash: a connection that proved itself before keeps its open subscriptions after a later revoke or change of access until it closes. Its next `req` or `subscribe` meets the `check`: a revoked token or a removed user closes the connection with `4403`, and a session that it may no longer read answers `session_not_found`. Reason: the transport gives the authority each connection at its `hello` only and has no list of connections by user that Hub could read after a restart.
- **The store file at a refused start.** A non-regular path (symlink, directory, FIFO) is rejected by `File.lstat/1` without modifying disk. A file of an unknown schema version fails with `{:error, {:store_version, n}}`.
- **A commit longer than the margin.** A write that begins its commit just before the deadline of its Hub call and whose commit takes longer than the margin of 1,000 ms (a slow disk) lands after its caller answered `timeout` (decision 5).
- **A product bounds its own callers of the Elixir API** (decision of the owner of 2026-11-06 on #868). The admission bound of decision 5 is 2,628 calls for the transport and the tools of #859; each process of the product that calls the Elixir API at the same moment can add one call past it. The Elixir API is called by trusted code in the VM of the product, as every other Core API is. The wire keeps its numbers, and Hub stores no count of callers.
- **The cap of Core is shared.** A `start` at the 64 live sessions of the Core gets `too_many_sessions` whoever holds them, so a user learns that the server is full, not which sessions run or whose. The cap of each user (decision 14) is the user's own.
- **The default owner's sessions past the 256-row sync of Core** (decision of the owner of 2026-11-06 on #868). The sync reads up to 256 newest saved sessions from `Helyx.Store`; older unsynced sessions can still be reached directly by id.
- **The time of a refusal.** The answers to an object of another user and to a missing id are equal; their times are not, as a lookup against `Helyx.Sessions.list_live/1` or `Helyx.Store` is not constant time.
- **A row outlives its deleted file until a resume.** The listings stat no file, so a row whose file was deleted stays in `sessions.saved` and `hub.records.search` until a `resume` `{id}` or a wake-up gets `not_found` from Core and Hub deletes the row. A row of the default owner too: the repair path of decision 8 writes and never deletes, so a file of a deleted session of the default owner stays listed until such a resume.
- **A thread link is only in the Hub row.** A thread is a coordinator concept, so Core names it in no header: the record of a `session_create` session holds `parent_kind = "thread"` from its start's upsert (decision 8, "The record shape"). A row that the repair path writes again, after `hub.records.delete` or a lost notice, has the `cwd`, `model`, `prompt`, and `active_at` of the header and no link, so the client shows no thread until the session starts again through `session_create`. Reason: a header field for a thread would make Core name a coordinator concept, and the derived id of the calling session is not a call.
- **A start at the cap counts its session twice for one call.** The feed adds the session of a start to the live set before its `result` frees the reserved place of the same start, so for the length of that one Hub call the user counts it twice, and a start that comes in that window can get `too_many_sessions` with one place free. The window ends at the `result`; the client starts again. Reason: the feed notice and the `result` come from two processes, and the place names the caller, not the session (decision 14).
- **A lost notice of the feed leaves no row until the repair path.** A notice that the feed dropped at the bound of a watcher (session-feed.md, "Bounds") comes back at the next poll of the wake-ups, which reads the live sessions again (decision 14). A write that failed or passed `@seen_ms`, a print run in another VM, and a file from before Hub each leave a session with no row, or with an `active_at` and `model` that moved later than the store shows, until the repair path writes it: the next scan of `sessions.saved`, the next `resume` of a folder, or the next `hub.records.get` or `hub.records.update` of the session. The derived answer of decision 8 serves a check that knows only that the session runs. Reason: a watcher of the feed never waits for the store, so a slow store loses a notice rather than the session.
- **The secret of a subscription is in the store.** The store file has mode 0600 in a folder that its group and other users cannot write, the protection of token keys (decision 2). A backup or a copy that someone else reads holds it, as it holds the token keys; a secret that leaks is ended by deleting the subscription.
- **The timing of a webhook refusal.** An unknown id pays one HMAC with a random key and a wrong signature pays one with the real secret, so a probe cannot learn from the work whether the id exists. The lookup and the compare are not a constant time in the storage access, and a network observer could still time the difference between a missing row and a present one; the one-HMAC rule is what the endpoint promises.
- **The Hub process reads each webhook body.** The lookup, the HMAC, and the render of a body of up to 1,048,576 bytes run in the Hub process, so each acceptance holds Hub for the time of one HMAC-SHA256 and one scan of the body (a few milliseconds), and the 16 webhook requests that the transport handles at once can delay other Hub calls by their sum. Reason: the secret and the pending and hourly counts stay in the one process that owns the store; the transport gate of 16 bounds the delay.
- **An `unconfirmed` delivery holds its pending place.** Step 2 of decision 12 writes `unconfirmed` before the send, so a row in flight and a row that ended `unconfirmed` look the same, and both count toward the 16 pending deliveries of a subscription until the prune of its ended rows two hours after acceptance. Sixteen `unconfirmed` deliveries (each needs a Hub crash, a killed Task, or a prompt call with no answer) make the endpoint answer 429 for up to two hours. Reason: a row in flight must count, or a put-back passes the cap; the session may have taken an `unconfirmed` prompt.
- **A delivery Task that dies after the send is decided.** A Task killed at its 120,000 ms limit, or one that crashes, after step 2 of decision 12 leaves its row `unconfirmed`, but no `settle` writes that outcome to the subscription, so the listing keeps the outcome before it. The row still counts toward the 16 pending deliveries until its prune. Reason: the outcome moves the subscription only from the Task's answer; the `:DOWN` of a Task carries no answer.
- **No delivery history for a subscription.** A subscription shows only its last outcome and whether it holds a pending delivery. The rows of its deliveries are pruned two hours after they end; a sender that needs the history reads its own record.
- **A webhook sender retries.** The endpoint answers 429 or 503 with no `Retry-After` header and Hub does not retry a refused acceptance; the sender (GitHub, a small sync process) decides, as it does for any HTTP endpoint.
- **A refused subscription ends without a run.** A subscription of a session that the user no longer owns ends with `refused` at its next delivery; the endpoint answers 404 from then on. The user reads it in `hub.subscriptions.list` and deletes it. A sender that keeps posting gets 404 and its own retries stop.
- **A delivery row is a schedule row.** The 16 pending deliveries of a subscription are rows of decision 12 (the cap counts them as Bounds states), so the pending deliveries of a Hub are at most the 16 of each subscription, and the poll and the Task bounds of decision 12 hold unchanged. A row whose Task is between the decide step and a put-back counts as pending, so the cap holds across that window; a row that ends `unconfirmed` keeps its place until it is pruned two hours after its acceptance.
- **No folder isolation between users.** Every user of a Hub runs tools as the OS user of the server, in any folder that `start` admits (decision 1).

## Out of scope

- Executor assignment: after the ADR of remote hands (#856), ADR 0010, Consequences, item 4.
- Push notifications, routing across nodes, and OIDC: later tickets when a deployment needs them (ADR 0010, Consequences, item 5).
- Event subscriptions over OIDC and a product UI that makes one: the subscriptions of #921 are made by the Elixir API and the wire, and the agent lists and deletes them; no product screen or command makes one yet.
- An event filter on a subscription: the sender chooses its events, and the agent reads the payload and can ignore it.
- Users made or removed over the wire, and a command of `helyx` that does it: a product ticket when a second user is needed.
- Legacy schema migrations: Hub creates fresh stores directly at `_helyx_meta` version `1` and refuses databases of any other version or unrecognized schema.
- Several humans in one session, billing, and a web client (ADR 0010).
- A calendar rule with time zones for schedules (Accepted holes).
