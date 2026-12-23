//! The types that cross the bindings to Swift (`docs/features/client-kit.md`,
//! "Bindings for Swift"). UniFFI cannot pass a reference or a lifetime, so
//! each type here is owned: it is a copy of a type of the core or of the
//! network layer, made at the edge (`convert`).

/// Why a call of the bindings did nothing.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Error)]
pub enum NetError {
    /// The host gave an input that the server does not take, so nothing goes
    /// on the wire.
    Invalid { reason: String },
    /// The network thread has stopped: its command channel is gone.
    Stopped,
    /// The listener of the host failed on a change.
    Listener { reason: String },
}

impl std::fmt::Display for NetError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            NetError::Invalid { reason } => write!(f, "{reason}"),
            NetError::Stopped => write!(f, "the connection has stopped"),
            NetError::Listener { reason } => write!(f, "the listener failed: {reason}"),
        }
    }
}

impl std::error::Error for NetError {}

impl From<uniffi::UnexpectedUniFFICallbackError> for NetError {
    fn from(error: uniffi::UnexpectedUniFFICallbackError) -> NetError {
        NetError::Listener {
            reason: error.reason,
        }
    }
}

/// What the host receives on each change of the network layer: the state that
/// the desktop window draws from (`Shared`), as owned values.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Snapshot {
    /// The state of the connection, for a person.
    pub line: String,
    /// The line of the followed session when it waits for a place or ended.
    pub follow_line: Option<String>,
    /// The session that the host follows.
    pub followed: Option<String>,
    /// The live sessions of the server, from `sessions.live` on a server with
    /// no Hub.
    pub live: Vec<LiveSession>,
    /// The records of the user's feed, in the order of the server: waiting
    /// first, then the newest activity, then the session id. The list of a
    /// server with a Hub.
    pub records: Vec<Record>,
    /// Whether the user owns more records than `records` holds.
    pub records_more: bool,
    /// Whether the connection has a records feed: false on a server with no
    /// Hub, whose list is `live`.
    pub records_feed: bool,
    /// The saved sessions, newest first.
    pub saved: Vec<SavedSession>,
    /// The `next` of the last page of saved sessions, when more exist.
    pub saved_next: Option<String>,
    /// The requests of the host, oldest first.
    pub requests: Vec<RequestLine>,
    /// The outcome of each numbered send since the snapshot before.
    pub outcomes: Vec<Outcome>,
    /// The folded state of the followed session, when the client holds it.
    pub session: Option<SessionState>,
    /// The provider plugins of the server and their models, from the
    /// `providers.list` of each welcome, without the test provider `fake`
    /// that a host never offers.
    pub providers: Vec<Provider>,
    /// The worktrees of the `worktrees.list` replies, one for each path, the
    /// newest reply last.
    pub worktrees: Vec<Worktree>,
    /// The `ok` replies of the git and helper ops since the snapshot before,
    /// oldest first: the git replies, then the others. Each comes once. An
    /// error comes as the outcome of its numbered send.
    pub replies: Vec<WireReply>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LiveSession {
    pub id: String,
    pub instance_id: String,
    pub cwd: Option<String>,
    pub model: String,
    pub running: bool,
}

/// One record of the user's feed, as the sidebar shows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Record {
    pub session: String,
    pub title: String,
    /// The first prompt of the session, uncut: a host cuts it for its row.
    pub prompt: String,
    pub cwd: Option<String>,
    pub model: String,
    pub status: Status,
    /// The session of the parent, when the record has one.
    pub parent: Option<String>,
    /// The kind of the link to `parent`, when the record has one.
    pub parent_kind: Option<ParentKind>,
    /// The last activity, as the server counts it.
    pub active_at: u64,
    /// The project of the record under a Hub, when it has one.
    pub project: Option<String>,
    pub labels: Vec<String>,
    pub archived: bool,
    pub created_at: u64,
    pub updated_at: u64,
    /// The name of the owner of the record.
    pub owner: String,
    /// The inbox triage of the record (`docs/features/hub.md`, "Inbox").
    pub inbox: Inbox,
}

/// How a record links to its parent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ParentKind {
    Child,
    Thread,
}

/// The inbox triage of a record: its stored fields, each time in Unix
/// seconds, and the derived `state` and `unread`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Inbox {
    pub pinned: bool,
    pub snoozed_until: Option<u64>,
    pub settled_at: Option<u64>,
    pub archived_at: Option<u64>,
    pub last_read_seq: u64,
    pub state: InboxState,
    /// A turn of the session ended after the seq that the user read.
    pub unread: bool,
}

/// The derived inbox state of a record.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum InboxState {
    Working,
    Waiting,
    Active,
    Settled,
    Archived,
}

/// Why a provider is unavailable or has no models, when reported by the server.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ProviderReason {
    NotFound,
    Unauthenticated,
    NoModels,
    Unavailable,
}

/// A provider plugin of the server, from `providers.list`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Provider {
    pub id: String,
    /// A harness runs its own program; else the provider is an API.
    pub harness: bool,
    /// The local check of the server: its key or its program is there.
    pub available: bool,
    pub models: Vec<String>,
    /// The facts of each of `models`; empty from a server that sends none.
    pub model_info: Vec<ModelInfo>,
    /// Optional reason why the provider is unavailable or has no models.
    pub reason: Option<ProviderReason>,
}

/// How a model is billed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Billing {
    Subscription,
    Api,
    Unknown,
}

/// The facts of one model of a provider.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelInfo {
    pub id: String,
    pub display_name: String,
    /// Confirmed subscription, direct metered API, or managed by the provider.
    pub billing: Billing,
    pub context_window: Option<u64>,
    /// The efforts that `set_model_with_effort` takes for the model.
    pub effort_levels: Vec<String>,
    pub default_effort: Option<String>,
    /// Older than the provider's current generation: a picker puts it behind
    /// "Show more".
    pub legacy: bool,
}

/// A worktree of a repository, from `worktrees.list`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Worktree {
    pub path: String,
    /// None when the head is detached.
    pub branch: Option<String>,
    /// None before the first commit.
    pub head: Option<String>,
    /// The changed and untracked files.
    pub dirty: u64,
    /// The commits ahead of and behind the upstream; none with no upstream.
    pub ahead: Option<u64>,
    pub behind: Option<u64>,
}

/// The `ok` reply of a git or helper op, which the host takes once.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum WireReply {
    /// A `git.diff`: the unified diff text and its files; `truncated` when
    /// the server cut either.
    GitDiff {
        send: u64,
        diff: String,
        truncated: bool,
        files: Vec<GitFile>,
    },
    /// A `git.commit`: the sha of the new commit.
    GitCommit {
        sha: String,
    },
    /// A `git.push`: the end of the git output.
    GitPush {
        output: String,
    },
    /// A `session.aside`: the answer to the side question.
    Aside {
        text: String,
    },
    /// A `session.handoff`: the draft prompt and the session it came from.
    Handoff {
        prompt: String,
        source_session: String,
    },
    /// A `sessions.search`: the hits, best match first.
    SessionsSearch {
        hits: Vec<SearchHit>,
    },
    /// A `voice.transcribe`: the transcript.
    Transcript {
        text: String,
    },
    MobileManifest {
        send: u64,
        json: String,
    },
    /// A `checkpoints.list`: the checkpoints of the session, newest first.
    /// `send` is the number of the send, so the host knows the session that
    /// it asked for.
    CheckpointsList {
        send: u64,
        checkpoints: Vec<Checkpoint>,
    },
    /// A `checkpoints.diff`: the unified diff; `truncated` when the server
    /// cut it.
    CheckpointsDiff {
        send: u64,
        diff: String,
        truncated: bool,
    },
    /// A `checkpoints.restore`: the turn whose checkpoint the work tree has
    /// now.
    CheckpointsRestore {
        turn_id: String,
    },
    /// The result of a custom op (`Connection::invoke_op`): its op, and the
    /// result object of the server as JSON text.
    Custom {
        send: u64,
        op: String,
        json: String,
    },
}

/// A changed file of a `git.diff`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitFile {
    pub path: String,
    /// `added`, `modified`, `deleted`, or `untracked`.
    pub status: String,
    /// None for a binary or an untracked file.
    pub added: Option<u64>,
    pub removed: Option<u64>,
}

/// A saved session that a `sessions.search` found, with the text around its
/// best match.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SearchHit {
    pub id: String,
    pub cwd: Option<String>,
    pub model: String,
    pub mtime: u64,
    pub snippet: String,
}

/// A turn checkpoint of a session.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Checkpoint {
    pub turn_id: String,
    /// `refs/helyx/checkpoints/<session>/<turn_id>`.
    pub ref_name: String,
    pub sha: String,
    /// POSIX milliseconds.
    pub created_at: u64,
}

/// One more route to a server: another host and port of the same server,
/// such as its Tailscale address after its LAN one. A connection that fails
/// to open tries the next route before the pause of the reconnect.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Route {
    /// A DNS name or an IP address, without brackets.
    pub host: String,
    pub port: u16,
}

/// How a harness asks before it acts (`docs/features/harness-modes.md`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PermissionMode {
    /// Asks before each tool that changes anything.
    Supervised,
    /// Takes file edits without asking.
    AutoAcceptEdits,
    /// Lets the harness decide.
    Auto,
    /// Asks nothing: the default of the server.
    FullAccess,
}

/// Whether a harness plans, read-only, before it acts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum InteractionMode {
    Default,
    Plan,
}

/// The inbox triage of `Connection::organize_session`. A time is in Unix
/// seconds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum OrganizeAction {
    Pin,
    Unpin,
    /// Hides the record until the time, at most 366 days ahead.
    Snooze {
        until: u64,
    },
    Unsnooze,
    Settle,
    /// Ends a settle or an archive.
    Reopen,
    Archive,
    /// Marks the session read up to the seq of its instance, or up to its
    /// last turn end that the server knows when none.
    MarkRead {
        seq: Option<u64>,
    },
}

/// The scope of a `git.diff`: the work tree and the index against `HEAD`,
/// or the commits of the branch since its base.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DiffScope {
    Uncommitted,
    Branch,
}

/// The worktree of a start: the session runs in a new git worktree on the
/// branch `helyx/<branch>`, at `base` (`HEAD` when none), or at the remote
/// default branch with `start_from_origin` and no `base`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewWorktree {
    pub branch: String,
    pub base: Option<String>,
    pub start_from_origin: bool,
}

/// The options of a `voice.transcribe`: the MIME type of the audio (such as
/// `audio/mp4`), a language code, the draft text around the cursor, and the
/// model ref that cleans the transcript.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct Transcribe {
    pub mime: Option<String>,
    pub language: Option<String>,
    pub draft: Option<String>,
    pub cleanup_model: Option<String>,
}

/// The derived status of a record: `waiting` while the session has an open
/// ask, else the status of its live session, or `stopped`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Status {
    Idle,
    Running,
    Waiting,
    Stopped,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SavedSession {
    pub id: String,
    pub cwd: Option<String>,
    pub model: String,
    pub mtime: u64,
    pub prompt: String,
}

/// One request of the host, as its status line shows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RequestLine {
    pub id: String,
    /// The op of the request, such as `prompt`.
    pub op: String,
    /// The op and a short text, for a person.
    pub label: String,
    pub state: RequestState,
    /// The number of the send that this request is, when the host waits for
    /// its outcome.
    pub send: Option<u64>,
}

/// The state of one request of the host.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RequestState {
    /// Sent, and the server has not answered.
    Pending,
    /// The server answered `ok`.
    Ok,
    /// The server answered with this error, or the client refused the request
    /// before it went, which `not sent` says as its code.
    Error { code: String, text: String },
    /// The connection ended before the reply: the result is unknown, and the
    /// user decides whether to send it again.
    Unknown,
}

/// The outcome of a send that the host numbered.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SendOutcome {
    /// The client took it: the request waits for its reply.
    Pending,
    /// The server answered `ok`.
    Ok,
    /// The client refused it, the server answered an error, or the reply was
    /// lost. The reason is for the host's line.
    Failed { reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Outcome {
    pub send: u64,
    pub outcome: SendOutcome,
}

/// The folded state of the followed session, as the desktop window draws it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SessionState {
    /// The instance of the last snapshot.
    pub instance_id: Option<String>,
    /// The `seq` of the last event applied.
    pub seq: u64,
    pub model: String,
    /// True from a snapshot with a turn or a `turn_start`, until a `turn_end`.
    pub running: bool,
    /// True when the server holds older messages than the tail.
    pub more: bool,
    pub queue: Queue,
    /// The notices and turn errors, for a person, oldest first.
    pub notices: Vec<String>,
    /// The open asks, oldest first.
    pub asks: Vec<Ask>,
    /// The ask that the host answers now: the oldest open ask of a kind that
    /// the host reads (`form` or `approval`), when one is open
    /// (`docs/features/ios-app.md`, "The open ask").
    pub answering: Option<String>,
    /// The transcript rows, oldest first, with each tool result paired to its
    /// call.
    pub rows: Vec<Row>,
    /// The assistant message that streams now.
    pub partial: Option<Message>,
    /// The UI blocks that the session shows, in their order.
    pub ui_blocks: Vec<Shown>,
    /// The outcome of the last turn that ended after the snapshot, none
    /// before one ends.
    pub outcome: Option<TurnOutcome>,
    /// The usage totals over every message of the transcript, with the
    /// context estimate.
    pub usage: Usage,
}

/// How a turn ended.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TurnOutcome {
    Done,
    Aborted,
    Error { text: String },
}

/// The usage totals of a session and its context estimate.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Usage {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    /// The sum of the known costs, none when no cost is known.
    pub cost: Option<f64>,
    /// The tokens of the last usage that had them; none before one.
    pub context_tokens: Option<u64>,
    /// The context window of the model of that usage.
    pub context_window: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Record)]
pub struct Queue {
    pub steers: u64,
    pub follow_ups: u64,
    pub running: u64,
    pub held: u64,
    pub waiting: u64,
}

/// An ask of the session: a question of a tool, with its parsed UI block view.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Ask {
    pub ask_id: String,
    pub call_id: String,
    pub tool: String,
    /// The request of the ask, already decoded into a view by the core.
    pub request: BlockView,
}

/// How a host draws a UI block: the view that `vocabulary::View` reads from a
/// block, as owned values, with the fallback text of the block. The host parses
/// no JSON.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BlockView {
    /// A `form`, the request of an ask: its questions, as the core reads them.
    /// The transcript shows `text` when the form is not the open ask.
    Form {
        text: String,
        questions: Vec<FormQuestion>,
    },
    /// An `approval`: the tool of the call, its provider (none for a Helyx
    /// tool), and the JSON text of its arguments. The transcript shows `text`
    /// when the approval is not the open ask.
    Approval {
        text: String,
        tool: String,
        provider: Option<String>,
        arguments: String,
    },
    /// A `diff` of an `edit` or a `write` result: the lines that a view
    /// draws, at most `vocabulary::SHOWN_DIFF_LINES` in the order of the
    /// hunks, and the count of the lines left out, so every client shows the
    /// same. `added` and `removed` count the whole change. `cut` says that
    /// the server or the emitter cut the block.
    Diff {
        text: String,
        path: String,
        added: u64,
        removed: u64,
        hunks: Vec<DiffHunk>,
        omitted_lines: u64,
        cut: bool,
    },
    /// An `html` block: a self-contained HTML document that the host shows
    /// in a sandbox with scripts and an opaque origin, in a frame of
    /// `height` pixels (120 to 1,200) under `title`. It is not an input:
    /// `answering` skips it. `cut` says that the server cut the block.
    Html {
        text: String,
        title: String,
        html: String,
        height: u32,
        cut: bool,
    },
    /// A `secret`, the request of an ask of `request_secret`: the label of
    /// the value, a hint of where to find it, and its delivery (`file` or
    /// `inline`). The answer is `AskAnswer::Secret` or `AskAnswer::Cancel`.
    Secret {
        text: String,
        label: String,
        hint: Option<String>,
        delivery: String,
    },
    /// Any other kind, or a block whose fields the core cannot read: the host
    /// shows `text`. A text that is not a block at all has an empty `kind`.
    Text { kind: String, text: String },
}

/// A hunk of a `diff`, with the lines of it that a view draws.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffHunk {
    pub old_start: u64,
    pub old_lines: u64,
    pub new_start: u64,
    pub new_lines: u64,
    pub lines: Vec<DiffLine>,
}

/// One line of a hunk, its line numbers read from the start of its hunk.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffLine {
    pub kind: DiffLineKind,
    /// The line without its sign.
    pub text: String,
    /// The line number in the old text: none for an added line.
    pub old: Option<u64>,
    /// The line number in the new text: none for a removed line.
    pub new: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DiffLineKind {
    Context,
    Removed,
    Added,
}

/// One question of a `form`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FormQuestion {
    pub question: String,
    pub header: String,
    pub options: Vec<FormOption>,
    /// A single pick when false. The core reads an absent field as false.
    pub multi_select: bool,
}

/// One option of a question of a `form`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FormOption {
    pub label: String,
    pub description: String,
}

/// One item of the answer of a `form`, in the order of its questions: the
/// labels that the user picked, and the text of the Other line, or none.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FormAnswerItem {
    pub selected: Vec<String>,
    pub other: Option<String>,
}

/// The answer to an open ask, passed directly without a JSON string round-trip.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AskAnswer {
    Approval {
        allow: bool,
    },
    Form {
        items: Vec<FormAnswerItem>,
    },
    /// The value of a `secret`.
    Secret {
        value: String,
    },
    /// Cancels a `form` or a `secret`, as the desktop app does.
    Cancel,
}

/// A UI block that the session shows: of a tool call, or of the turn when
/// `call_id` is none.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Shown {
    pub call_id: Option<String>,
    pub key: String,
    /// The block, already decoded into a view by the core.
    pub block: BlockView,
}

/// One row of the transcript.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum Row {
    /// A user or an assistant message.
    Message { message: Message },
    /// A tool call of the assistant message before it, with its result when
    /// the result came.
    Call {
        call: Block,
        result: Option<Message>,
    },
    /// A tool result with no open call of its id, or with no call id.
    Orphan { message: Message },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Message {
    pub id: String,
    pub role: Role,
    pub content: Vec<Block>,
    pub model: Option<String>,
    pub stop_reason: Option<String>,
    pub tool_call_id: Option<String>,
    pub tool_name: Option<String>,
    pub is_error: bool,
    /// The UI blocks of a tool result, already decoded into views by the core.
    pub ui_blocks: Vec<BlockView>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Role {
    User,
    Assistant,
    ToolResult,
}

/// A block of a message.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum Block {
    Text {
        text: String,
    },
    Thinking {
        text: String,
    },
    ToolCall {
        id: String,
        name: String,
        /// The arguments of the call, as a JSON text.
        arguments: String,
    },
    /// A block kind that this client does not know, which a renderer shows as
    /// a placeholder with its kind.
    Unknown {
        kind: String,
    },
}
