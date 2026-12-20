//! The operations that a host sends to a session, typed (`docs/features/
//! wire-protocol.md`, "Operations"): `prompt`, `steer`, `follow_up`, `abort`,
//! `stop`, `set_model`, `set_mode`, `compact`, the answer of an ask, `start`,
//! `resume`, `sessions.saved`, `providers.list`, `worktrees.list`,
//! `worktrees.remove`, `git.diff`, `git.commit`, `git.push`,
//! `checkpoints.list`, `checkpoints.diff`, `checkpoints.restore`,
//! `voice.transcribe`, `session.organize`, `sessions.search`, `session.aside`,
//! `session.handoff`, `pair.create`, `pair.list`, and `pair.revoke`; and a
//! custom op of a product (`Operation::custom`), whose name and params the
//! product gives. A constructor checks its input, so
//! an `Operation` is one that the server takes; `params` gives the params of
//! the schema, and `name` the op. The deadline of each op is the table of the wire,
//! "Deadlines"; the server owns it, and the client records it with the
//! request, not a timer.
//!
//! The text of a message is a Rust `String`, so it is UTF-8 by its type: the
//! core checks its size, and no text reaches the wire that fails the UTF-8
//! check of the server.

use crate::json::{self, Json, object};
use crate::parts::REQUEST_BYTES;
use crate::ui_block;
use std::time::Duration;

/// The largest text of a `prompt`, `steer`, `follow_up`, or `compact`
/// (`Helyx.Session.max_text_bytes/0`).
pub const MAX_TEXT_BYTES: usize = 4 * 1_048_576;
/// The largest model ref of a `set_model`, in bytes (`Helyx.ModelRef`).
pub const MAX_MODEL_BYTES: usize = 256;
/// The largest effort of a `set_model`, in bytes (`effort_bytes` of the wire).
pub const MAX_EFFORT_BYTES: usize = 32;
/// The largest answer of an ask, as its JSON encode
/// (`Helyx.Session.max_answer_bytes/0`).
pub const MAX_ANSWER_BYTES: usize = 16_384;
/// The prefix of the ref of a turn checkpoint (`Helyx.Checkpoint`).
const CHECKPOINT_PREFIX: &str = "refs/helyx/checkpoints/";
/// The largest `limit` of a `sessions.saved` page.
pub const MAX_LIMIT: u64 = 256;
/// The bytes of a folder that a `start` or a `resume` takes: the longest
/// path of macOS (`PATH_MAX`), so a field cannot grow past a path.
pub const MAX_CWD_BYTES: usize = 1_024;
/// The largest branch name of a new worktree (`Helyx.Worktree`).
pub const MAX_BRANCH_BYTES: usize = 64;
/// The largest base of a new worktree (`Helyx.Worktree`).
pub const MAX_BASE_BYTES: usize = 256;
/// The largest base64 of the audio of a `voice.transcribe`: that of
/// 25 MiB of audio (`Helyx.Voice.max_audio_bytes/0`). The request size of
/// the wire holds a request to less in practice.
pub const MAX_AUDIO_BASE64_BYTES: usize = (25 * 1_048_576_usize).div_ceil(3) * 4;
/// The largest query of a `sessions.search`, in bytes (`Helyx.Store.search/3`).
pub const MAX_QUERY_BYTES: usize = 1_000;
/// The largest `limit` of a `sessions.search`.
pub const MAX_SEARCH_LIMIT: u64 = 100;
/// The largest question of a `session.aside` or goal of a `session.handoff`
/// (`Helyx.Aside`, `Helyx.Handoff`).
pub const MAX_ASIDE_BYTES: usize = 65_536;
/// The largest name of a paired peer, in bytes
/// (`Helyx.Transport.WebSocket.Pairing.name_bytes/0`).
pub const MAX_PEER_NAME_BYTES: usize = 64;
/// The largest deadline an extension op may declare on the server
/// (`Helyx.Transport.WebSocket.Extension`, 300,000 ms).
pub const MAX_CUSTOM_DEADLINE: Duration = Duration::from_secs(300);
/// The largest name of a custom op, in bytes.
pub const MAX_OP_BYTES: usize = 128;
/// The JSON values of the params of a custom op: the 65,536 values that the
/// server decodes in one request (`request_values` of the wire), less the 8
/// of the `req` frame around the params. Each value and each object key
/// counts one.
pub const MAX_PARAMS_VALUES: usize = 65_536 - 8;
/// The deepest nesting of the params of a custom op, the object of the
/// params included: 63 levels, so the enclosing `req` / `res` envelope fits
/// within the 64-level wire depth bound.
pub const MAX_PARAMS_DEPTH: usize = 63;
/// The ops that change what the connection streams. The client keeps their
/// state (`Client::subscribe`, `Operation::records_subscribe`), so they do
/// not go as a custom op: the frames of a subscription that the client does
/// not know are a break of the wire contract.
const STREAM_OPS: &[&str] = &[
    "subscribe",
    "unsubscribe",
    "records.subscribe",
    "records.unsubscribe",
];

/// An operation that the host sends, with its checks done. Its fields are
/// private, so the only way to make one is a constructor, which checks its
/// input: the host cannot hold an operation that the server refuses for its
/// text, its answer, or its folder.
#[derive(Debug, Clone, PartialEq)]
pub struct Operation(Request);

#[derive(Debug, Clone, PartialEq)]
enum Request {
    Prompt {
        session: String,
        text: String,
    },
    Steer {
        session: String,
        text: String,
    },
    FollowUp {
        session: String,
        text: String,
    },
    Abort {
        session: String,
    },
    /// A `stop` of a session: its running turn aborts first, then it ends.
    Stop {
        session: String,
    },
    /// A `set_model` of the next turn of a session.
    SetModel {
        session: String,
        model: String,
        effort: Option<String>,
    },
    /// A `set_mode` of a session: an absent mode stays as it is.
    SetMode {
        session: String,
        permission: Option<PermissionMode>,
        interaction: Option<InteractionMode>,
    },
    /// A `compact` of a session, with its instructions when it has them.
    Compact {
        session: String,
        text: String,
    },
    Answer {
        session: String,
        ask_id: String,
        answer: Json,
    },
    Start {
        cwd: String,
        model: Option<String>,
        worktree: Option<NewWorktree>,
        permission: Option<PermissionMode>,
        interaction: Option<InteractionMode>,
        effort: Option<String>,
    },
    /// A `resume` of a session id.
    Resume {
        id: String,
    },
    /// A `resume` of the newest session of a folder.
    ResumeFolder {
        cwd: String,
    },
    Saved(Saved),
    /// The provider plugins of the server.
    Providers,
    /// The worktrees of the repository of a folder.
    WorktreesList {
        cwd: String,
    },
    /// The removal of a worktree that the server made.
    WorktreesRemove {
        path: String,
        force: bool,
    },
    /// The diff of the repository of a folder.
    GitDiff {
        cwd: String,
        scope: DiffScope,
        base: Option<String>,
    },
    /// A commit of every change, or of `paths` only.
    GitCommit {
        cwd: String,
        message: String,
        paths: Option<Vec<String>>,
    },
    /// A push of the current branch.
    GitPush {
        cwd: String,
    },
    /// The turn checkpoints of a session.
    CheckpointsList {
        session: String,
    },
    /// The diff from a checkpoint to another, or to the work tree.
    CheckpointsDiff {
        session: String,
        from: String,
        to: Option<String>,
    },
    /// A restore of the work tree of a session to a checkpoint.
    CheckpointsRestore {
        session: String,
        turn_id: String,
    },
    /// An inbox triage of a record of a Hub (`docs/features/hub.md`, "Inbox").
    Organize {
        session: String,
        action: Organize,
    },
    /// The records feed of the user (`docs/features/live-records.md`).
    RecordsSubscribe,
    RecordsUnsubscribe,
    /// A transcription of base64 audio with the transcriber of the server.
    PushRegister {
        device: String,
        token: String,
        platform: String,
    },
    PushUnregister {
        device: String,
    },
    MobileManifest {
        platform: String,
    },
    MobileHealth {
        version: String,
        status: String,
    },
    VoiceTranscribe {
        audio: String,
        options: Transcribe,
    },
    /// A full-text search of the saved sessions.
    SessionsSearch {
        query: String,
        cwd: Option<String>,
        limit: Option<u64>,
    },
    /// A `/btw` side question about a session; the session does not change.
    Aside {
        session: String,
        text: String,
        model: Option<String>,
    },
    /// A draft of the first prompt of a fresh session from a session.
    Handoff {
        session: String,
        goal: Option<String>,
        model: Option<String>,
    },
    /// A link that pairs a peer of the public listener.
    PairCreate {
        kind: PeerKind,
        name: String,
    },
    /// The paired peers of the server.
    PairList,
    /// The end of the pairing of a peer.
    PairRevoke {
        kind: PeerKind,
        name: String,
    },
    /// An op that the core has no type for, such as the op of a product
    /// extension: its name and its params go as they are.
    Custom {
        op: String,
        params: Json,
    },
}

/// The kind of a paired peer (`"client"`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerKind {
    Client,
}

impl PeerKind {
    /// The kind of the wire, or `Invalid::PeerKind` for another text.
    pub fn parse(kind: &str) -> Result<PeerKind, Invalid> {
        match kind {
            "client" => Ok(PeerKind::Client),
            _ => Err(Invalid::PeerKind),
        }
    }

    /// The value of the schema.
    pub fn as_str(self) -> &'static str {
        match self {
            PeerKind::Client => "client",
        }
    }
}

/// How a harness asks before it acts (`docs/features/harness-modes.md`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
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

impl PermissionMode {
    /// The value of the schema.
    pub fn as_str(self) -> &'static str {
        match self {
            PermissionMode::Supervised => "supervised",
            PermissionMode::AutoAcceptEdits => "auto_accept_edits",
            PermissionMode::Auto => "auto",
            PermissionMode::FullAccess => "full_access",
        }
    }
}

/// Whether a harness plans, read-only, before it acts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InteractionMode {
    Default,
    Plan,
}

impl InteractionMode {
    /// The value of the schema.
    pub fn as_str(self) -> &'static str {
        match self {
            InteractionMode::Default => "default",
            InteractionMode::Plan => "plan",
        }
    }
}

/// The params of a `sessions.saved` page: `cwd` for one folder, `after` the
/// `next` of the page before, and `limit` from 1 to `MAX_LIMIT`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Saved {
    pub cwd: Option<String>,
    pub after: Option<String>,
    pub limit: Option<u64>,
}

/// The worktree of a `start`: the session runs in a new git worktree on the
/// branch `helyx/<branch>`, at `base` (`HEAD` when none), or at the remote
/// default branch with `start_from_origin` and no `base`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct NewWorktree {
    pub branch: String,
    pub base: Option<String>,
    pub start_from_origin: bool,
}

/// The options of a `voice.transcribe`: the `mime` of the audio (such as
/// `audio/webm`), a `language` code, the `draft` text around the cursor, and
/// the `cleanup_model` ref that cleans the transcript.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Transcribe {
    pub mime: Option<String>,
    pub language: Option<String>,
    pub draft: Option<String>,
    pub cleanup_model: Option<String>,
}

/// The scope of a `git.diff`: the work tree and the index against `HEAD`,
/// or the commits of the branch since its base.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum DiffScope {
    #[default]
    Uncommitted,
    Branch,
}

impl DiffScope {
    /// The `scope` of the params.
    pub fn name(self) -> &'static str {
        match self {
            DiffScope::Uncommitted => "uncommitted",
            DiffScope::Branch => "branch",
        }
    }
}

/// The action of a `session.organize`. A time is in Unix seconds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Organize {
    Pin,
    Unpin,
    /// Hides the record until the time, at most 366 days ahead.
    Snooze(u64),
    Unsnooze,
    Settle,
    /// Ends a settle or an archive.
    Reopen,
    Archive,
    /// Marks the session read up to the seq of its instance, or up to its
    /// last turn end that the server knows when none.
    MarkRead(Option<u64>),
}

impl Organize {
    /// The `action` of the params.
    pub fn name(self) -> &'static str {
        match self {
            Organize::Pin => "pin",
            Organize::Unpin => "unpin",
            Organize::Snooze(_) => "snooze",
            Organize::Unsnooze => "unsnooze",
            Organize::Settle => "settle",
            Organize::Reopen => "reopen",
            Organize::Archive => "archive",
            Organize::MarkRead(_) => "mark_read",
        }
    }
}
/// Why the core did not make an operation: its input is not one that the
/// server takes, so nothing goes on the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Invalid {
    /// A text over `MAX_TEXT_BYTES`.
    TextTooLarge,
    /// An answer that is not a JSON object.
    AnswerNotObject,
    /// An answer whose JSON encode is over `MAX_ANSWER_BYTES`.
    AnswerTooLarge,
    /// An answer that holds a text which is not a JSON number or container,
    /// such as a number of `NaN`: the server would close the connection.
    AnswerNotJson,
    /// An answer with a number that is not an integer, such as `1e2`: the
    /// server re-encodes a number for the size of the answer, so its own
    /// count can pass the bound that the client counted.
    AnswerNumber,
    /// An answer with an integer of more than 100 digits, which the server
    /// refuses (`Helyx.Message.max_integer_digits/0`).
    AnswerInteger,
    /// A `limit` of 0, or one over `MAX_LIMIT`.
    Limit,
    /// A folder over `MAX_CWD_BYTES`.
    CwdTooLarge,
    /// A model ref over `MAX_MODEL_BYTES`, with whitespace or a control
    /// character, or with an empty provider or model.
    ModelRef,
    /// A branch that is not 1 to `MAX_BRANCH_BYTES` bytes of lowercase
    /// letters, digits, `.`, `_`, `/`, and `-`, with a letter or a digit
    /// first and no `..`.
    Branch,
    /// A base that is empty, over `MAX_BASE_BYTES`, starts with `-`, or has
    /// a NUL byte; or a base of a `git.diff` whose scope is not `Branch`.
    Base,
    /// A commit message that is blank, has a NUL byte, or is over
    /// `MAX_TEXT_BYTES`.
    Message,
    /// A list of commit paths that is empty, or a path that is empty or has
    /// a NUL byte.
    Paths,
    /// Audio whose base64 is empty or over `MAX_AUDIO_BASE64_BYTES`.
    Audio,
    /// A search query with no word, or over `MAX_QUERY_BYTES`.
    Query,
    /// A `limit` of a `sessions.search` outside 1 to `MAX_SEARCH_LIMIT`.
    SearchLimit,
    /// A question of a `session.aside` or a goal of a `session.handoff`
    /// over `MAX_ASIDE_BYTES`.
    AsideTooLarge,
    /// A checkpoint of a `checkpoints.diff` that is empty, or a full ref of
    /// another session.
    Checkpoint,
    /// An effort that is not 1 to `MAX_EFFORT_BYTES` bytes of lowercase
    /// letters, digits, `_`, and `-`.
    Effort,
    /// A peer kind that is not `client`.
    PeerKind,
    /// A peer name that is not 1 to `MAX_PEER_NAME_BYTES` bytes of a-z,
    /// 0-9, and `_`.
    PeerName,
    /// A custom op whose name is not 1 to `MAX_OP_BYTES` bytes of letters,
    /// digits, `.`, `_`, and `-`.
    Op,
    /// A custom op of a subscription (`subscribe`, `unsubscribe`,
    /// `records.subscribe`, `records.unsubscribe`): the client keeps the
    /// state of those.
    OpSubscription,
    /// Params of a custom op that are not a JSON object.
    ParamsNotObject,
    /// Params of a custom op that hold a text which is not a JSON number.
    ParamsNotJson,
    /// Params of a custom op over the request size, `MAX_PARAMS_VALUES`, or
    /// `MAX_PARAMS_DEPTH`: the server would close the connection.
    ParamsTooLarge,
}

impl Invalid {
    /// The line that a client shows a person.
    pub fn text(self) -> &'static str {
        match self {
            Invalid::TextTooLarge => "the text is over 4 MiB",
            Invalid::AnswerNotObject => "the answer is not a JSON object",
            Invalid::AnswerTooLarge => "the answer is over 16 KiB",
            Invalid::AnswerNotJson => "the answer is not JSON",
            Invalid::AnswerNumber => "the answer has a number that is not an integer",
            Invalid::AnswerInteger => "the answer has an integer over 100 digits",
            Invalid::Limit => "the limit of a page is 1 to 256",
            Invalid::CwdTooLarge => "the folder is over 1024 bytes",
            Invalid::ModelRef => "not a model ref: use provider/model",
            Invalid::Branch => {
                "the branch must be 1 to 64 bytes of a-z, 0-9, '.', '_', '/', and '-'"
            }
            Invalid::Base => "the base must be a commit name of at most 256 bytes",
            Invalid::Message => "the commit message is blank or too large",
            Invalid::Paths => "the paths must be a list of names that are not empty",
            Invalid::Audio => "the audio is empty or over 25 MiB",
            Invalid::Query => "the search has no word or is over 1000 bytes",
            Invalid::SearchLimit => "the limit of a search is 1 to 100",
            Invalid::AsideTooLarge => "the text is over 64 KiB",
            Invalid::Checkpoint => "the checkpoint is not one of the session",
            Invalid::Effort => "the effort must be 1 to 32 bytes of a-z, 0-9, '_', and '-'",
            Invalid::PeerKind => "the kind of a peer must be client",
            Invalid::PeerName => "the name must be 1 to 64 bytes of a-z, 0-9, and '_'",
            Invalid::Op => "the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'",
            Invalid::OpSubscription => "a subscription does not go as a custom op",
            Invalid::ParamsNotObject => "the params are not a JSON object",
            Invalid::ParamsNotJson => "the params are not JSON",
            Invalid::ParamsTooLarge => "the params are over the size of a request",
        }
    }
}

impl Operation {
    /// A `prompt` of `text`, the message of a turn that is not running.
    pub fn prompt(session: &str, text: &str) -> Result<Operation, Invalid> {
        message(text)?;
        Ok(Operation(Request::Prompt {
            session: session.to_owned(),
            text: text.to_owned(),
        }))
    }

    /// A `steer` of `text`: a message that joins the running turn.
    pub fn steer(session: &str, text: &str) -> Result<Operation, Invalid> {
        message(text)?;
        Ok(Operation(Request::Steer {
            session: session.to_owned(),
            text: text.to_owned(),
        }))
    }

    /// A `follow_up` of `text`: a message that the session runs after the
    /// running turn.
    pub fn follow_up(session: &str, text: &str) -> Result<Operation, Invalid> {
        message(text)?;
        Ok(Operation(Request::FollowUp {
            session: session.to_owned(),
            text: text.to_owned(),
        }))
    }

    /// An `abort` of the running turn of `session`.
    pub fn abort(session: &str) -> Operation {
        Operation(Request::Abort {
            session: session.to_owned(),
        })
    }

    /// A `stop` of `session`: a running turn aborts first, then the session
    /// ends and every subscription of it gets a `session_end`.
    pub fn stop(session: &str) -> Operation {
        Operation(Request::Stop {
            session: session.to_owned(),
        })
    }

    /// A `set_model` of `session`: the next turn uses `model`, and a running
    /// turn keeps its own. The ref takes the bounds of `Helyx.ModelRef`.
    pub fn set_model(session: &str, model: &str) -> Result<Operation, Invalid> {
        Operation::set_model_with_effort(session, model, None)
    }

    /// A `set_model` with the reasoning `effort` of the model, such as one of
    /// its `effort_levels` in `providers.list`; `None` is the default of the
    /// provider.
    pub fn set_model_with_effort(
        session: &str,
        model: &str,
        effort: Option<&str>,
    ) -> Result<Operation, Invalid> {
        model_ref(model)?;
        if let Some(effort) = effort {
            effort_level(effort)?;
        }
        Ok(Operation(Request::SetModel {
            session: session.to_owned(),
            model: model.to_owned(),
            effort: effort.map(str::to_owned),
        }))
    }

    /// A `set_mode` of `session`: a harness program of other modes closes
    /// once it is idle, so the next turn runs with the new modes. A `None`
    /// keeps that mode.
    pub fn set_mode(
        session: &str,
        permission: Option<PermissionMode>,
        interaction: Option<InteractionMode>,
    ) -> Operation {
        Operation(Request::SetMode {
            session: session.to_owned(),
            permission,
            interaction,
        })
    }

    /// A `compact` of `session`, with `text` as its instructions. An empty
    /// text sends none, so the default of the server holds.
    pub fn compact(session: &str, text: &str) -> Result<Operation, Invalid> {
        message(text)?;
        Ok(Operation(Request::Compact {
            session: session.to_owned(),
            text: text.to_owned(),
        }))
    }

    /// The `answer` of the ask `ask_id`: a JSON object of at most
    /// `MAX_ANSWER_BYTES` as encoded, whose raw texts are JSON, whose numbers
    /// are integers of at most 100 digits, as `Helyx.Session.check_answer/1`
    /// checks it and the forms send them.
    pub fn answer(session: &str, ask_id: &str, answer: Json) -> Result<Operation, Invalid> {
        check_answer(&answer)?;
        Ok(Operation(Request::Answer {
            session: session.to_owned(),
            ask_id: ask_id.to_owned(),
            answer,
        }))
    }

    /// A `start` of a new session in `cwd`, with the default model of the
    /// server when `model` is none.
    pub fn start(cwd: &str, model: Option<&str>) -> Result<Operation, Invalid> {
        Self::start_with(cwd, model, None, None, None, None)
    }

    /// Start in a new worktree with server defaults.
    pub fn start_worktree(
        cwd: &str,
        model: Option<&str>,
        worktree: NewWorktree,
    ) -> Result<Operation, Invalid> {
        Self::start_with(cwd, model, Some(worktree), None, None, None)
    }

    /// Bind all session options before the first prompt can run.
    pub fn start_with(
        cwd: &str,
        model: Option<&str>,
        worktree: Option<NewWorktree>,
        permission: Option<PermissionMode>,
        interaction: Option<InteractionMode>,
        effort: Option<&str>,
    ) -> Result<Operation, Invalid> {
        folder(cwd)?;
        if let Some(tree) = &worktree {
            branch(&tree.branch)?;
            if let Some(base) = &tree.base {
                commit(base)?;
            }
        }
        if let Some(value) = effort {
            effort_level(value)?;
        }
        Ok(Operation(Request::Start {
            cwd: cwd.to_owned(),
            model: model.map(str::to_owned),
            worktree,
            permission,
            interaction,
            effort: effort.map(str::to_owned),
        }))
    }

    /// A `resume` of the session `id`.
    pub fn resume(id: &str) -> Operation {
        Operation(Request::Resume { id: id.to_owned() })
    }

    /// A `resume` of the newest session of `cwd`.
    pub fn resume_folder(cwd: &str) -> Result<Operation, Invalid> {
        folder(cwd)?;
        Ok(Operation(Request::ResumeFolder {
            cwd: cwd.to_owned(),
        }))
    }

    /// A `sessions.saved` page.
    pub fn saved(saved: Saved) -> Result<Operation, Invalid> {
        if let Some(limit) = saved.limit
            && !(1..=MAX_LIMIT).contains(&limit)
        {
            return Err(Invalid::Limit);
        }
        if let Some(cwd) = &saved.cwd {
            folder(cwd)?;
        }
        Ok(Operation(Request::Saved(saved)))
    }

    /// A `providers.list`: the provider plugins of the server, with their
    /// kind, their local availability, and their models.
    pub fn providers_list() -> Operation {
        Operation(Request::Providers)
    }

    /// A `worktrees.list`: the worktrees of the repository of `cwd`, the
    /// main checkout first, each with its branch, head, and changes.
    pub fn worktrees_list(cwd: &str) -> Result<Operation, Invalid> {
        folder(cwd)?;
        Ok(Operation(Request::WorktreesList {
            cwd: cwd.to_owned(),
        }))
    }

    /// A `worktrees.remove` of the worktree at `path`; the server refuses a
    /// worktree with changes (`dirty_worktree`) unless `force`.
    pub fn worktrees_remove(path: &str, force: bool) -> Result<Operation, Invalid> {
        folder(path)?;
        Ok(Operation(Request::WorktreesRemove {
            path: path.to_owned(),
            force,
        }))
    }

    /// A `git.diff` of the repository of `cwd`; a `base` needs
    /// `DiffScope::Branch`.
    pub fn git_diff(cwd: &str, scope: DiffScope, base: Option<&str>) -> Result<Operation, Invalid> {
        folder(cwd)?;
        if let Some(base) = base {
            commit(base)?;
            if scope != DiffScope::Branch {
                return Err(Invalid::Base);
            }
        }
        Ok(Operation(Request::GitDiff {
            cwd: cwd.to_owned(),
            scope,
            base: base.map(str::to_owned),
        }))
    }

    /// A `git.commit` of every change of `cwd`, or of `paths` only.
    pub fn git_commit(
        cwd: &str,
        message: &str,
        paths: Option<Vec<String>>,
    ) -> Result<Operation, Invalid> {
        folder(cwd)?;
        if message.trim().is_empty() || message.contains('\0') || message.len() > MAX_TEXT_BYTES {
            return Err(Invalid::Message);
        }
        if let Some(paths) = &paths {
            let bad = |path: &String| path.is_empty() || path.contains('\0');
            if paths.is_empty() || paths.iter().any(bad) {
                return Err(Invalid::Paths);
            }
        }
        Ok(Operation(Request::GitCommit {
            cwd: cwd.to_owned(),
            message: message.to_owned(),
            paths,
        }))
    }

    /// A `git.push` of the current branch of `cwd`.
    pub fn git_push(cwd: &str) -> Result<Operation, Invalid> {
        folder(cwd)?;
        Ok(Operation(Request::GitPush {
            cwd: cwd.to_owned(),
        }))
    }

    /// A `checkpoints.list` of the turn checkpoints of `session`, newest
    /// first.
    pub fn checkpoints_list(session: &str) -> Operation {
        Operation(Request::CheckpointsList {
            session: session.to_owned(),
        })
    }

    /// A `checkpoints.diff` of `session` from the checkpoint `from` to `to`,
    /// or to the work tree with no `to`. Each is a turn id or the full ref
    /// `refs/helyx/checkpoints/<session>/<turn_id>` of the session.
    pub fn checkpoints_diff(
        session: &str,
        from: &str,
        to: Option<&str>,
    ) -> Result<Operation, Invalid> {
        checkpoint(session, from)?;
        to.map(|to| checkpoint(session, to)).transpose()?;
        Ok(Operation(Request::CheckpointsDiff {
            session: session.to_owned(),
            from: from.to_owned(),
            to: to.map(str::to_owned),
        }))
    }

    /// A `checkpoints.restore` of the work tree of `session` to the
    /// checkpoint of `turn_id`.
    pub fn checkpoints_restore(session: &str, turn_id: &str) -> Operation {
        Operation(Request::CheckpointsRestore {
            session: session.to_owned(),
            turn_id: turn_id.to_owned(),
        })
    }

    /// A `session.organize` of the record of `session` under a Hub.
    pub fn session_organize(session: &str, action: Organize) -> Operation {
        Operation(Request::Organize {
            session: session.to_owned(),
            action,
        })
    }
    /// The records feed of the user (`docs/features/live-records.md`).
    pub fn records_subscribe() -> Operation {
        Operation(Request::RecordsSubscribe)
    }

    /// Ends the records subscription of the connection.
    pub fn records_unsubscribe() -> Operation {
        Operation(Request::RecordsUnsubscribe)
    }

    /// Register an Expo destination on the authenticated connection.
    pub fn push_register(device: String, token: String, platform: String) -> Self {
        Self(Request::PushRegister {
            device,
            token,
            platform,
        })
    }

    /// Unregister an Expo destination on the authenticated connection.
    pub fn push_unregister(device: String) -> Self {
        Self(Request::PushUnregister { device })
    }

    /// Get the manifest over the paired connection, including its verification key.
    pub fn mobile_manifest(platform: String) -> Self {
        Self(Request::MobileManifest { platform })
    }

    /// Report a bundle launch using the existing operator credential.
    pub fn mobile_health(version: String, status: String) -> Self {
        Self(Request::MobileHealth { version, status })
    }

    /// A `voice.transcribe` of `audio_base64`, the base64 (RFC 4648, with
    /// padding) of the audio bytes.
    pub fn voice_transcribe(audio_base64: &str, options: Transcribe) -> Result<Operation, Invalid> {
        if audio_base64.is_empty() || audio_base64.len() > MAX_AUDIO_BASE64_BYTES {
            return Err(Invalid::Audio);
        }
        Ok(Operation(Request::VoiceTranscribe {
            audio: audio_base64.to_owned(),
            options,
        }))
    }

    /// A `sessions.search` of the text of the saved sessions: every word of
    /// `query` must appear. `cwd` keeps one folder; `limit` is 1 to
    /// `MAX_SEARCH_LIMIT`, default 20.
    pub fn sessions_search(
        query: &str,
        cwd: Option<&str>,
        limit: Option<u64>,
    ) -> Result<Operation, Invalid> {
        if query.len() > MAX_QUERY_BYTES || query.split_whitespace().next().is_none() {
            return Err(Invalid::Query);
        }
        if let Some(limit) = limit
            && !(1..=MAX_SEARCH_LIMIT).contains(&limit)
        {
            return Err(Invalid::SearchLimit);
        }
        if let Some(cwd) = cwd {
            folder(cwd)?;
        }
        Ok(Operation(Request::SessionsSearch {
            query: query.to_owned(),
            cwd: cwd.map(str::to_owned),
            limit,
        }))
    }

    /// A `session.aside`: a `/btw` question about `session`, answered by one
    /// call of `model` (default: the model of the session). A running turn
    /// goes on, and the transcript does not change.
    pub fn session_aside(
        session: &str,
        text: &str,
        model: Option<&str>,
    ) -> Result<Operation, Invalid> {
        aside_text(text)?;
        model.map(model_ref).transpose()?;
        Ok(Operation(Request::Aside {
            session: session.to_owned(),
            text: text.to_owned(),
            model: model.map(str::to_owned),
        }))
    }

    /// A `session.handoff`: a draft of the first prompt of a fresh session
    /// that goes on from `session`, focused on `goal` when it has one.
    pub fn session_handoff(
        session: &str,
        goal: Option<&str>,
        model: Option<&str>,
    ) -> Result<Operation, Invalid> {
        goal.map(aside_text).transpose()?;
        model.map(model_ref).transpose()?;
        Ok(Operation(Request::Handoff {
            session: session.to_owned(),
            goal: goal.map(str::to_owned),
            model: model.map(str::to_owned),
        }))
    }

    /// A `pair.create`: a link that pairs a client (`kind` `"client"`)
    /// named `name`, 1 to `MAX_PEER_NAME_BYTES` bytes of a-z, 0-9, and `_`.
    pub fn pair_create(kind: &str, name: &str) -> Result<Operation, Invalid> {
        let kind = PeerKind::parse(kind)?;
        peer_name(name)?;
        Ok(Operation(Request::PairCreate {
            kind,
            name: name.to_owned(),
        }))
    }

    /// A `pair.list` of the paired peers of the server.
    pub fn pair_list() -> Operation {
        Operation(Request::PairList)
    }

    /// A `pair.revoke`: the peer forgets its pairing, and its connection
    /// closes.
    pub fn pair_revoke(kind: &str, name: &str) -> Result<Operation, Invalid> {
        let kind = PeerKind::parse(kind)?;
        peer_name(name)?;
        Ok(Operation(Request::PairRevoke {
            kind,
            name: name.to_owned(),
        }))
    }

    /// An op that the core has no type for, such as the op of a product
    /// extension (`Helyx.Transport.WebSocket.Extension`), with its `params`
    /// as they go on the wire. The reply comes as `Reply::Custom` with the
    /// result object as the server sent it, and an error keeps the code of
    /// the extension. The name of a typed op is taken too: its reply is then
    /// read as a custom one, with no check of its shape. The subscription
    /// ops are refused, as the client keeps their state.
    pub fn custom(op: impl Into<String>, params: Json) -> Result<Operation, Invalid> {
        let op = op.into();
        check_custom_op(&op)?;
        check_params(&op, &params)?;
        Ok(Operation(Request::Custom { op, params }))
    }

    /// `Operation::custom` with the params as JSON text, for a host that
    /// holds them so. Enforces request byte, value, and depth bounds during
    /// decode so oversized payloads never allocate an unbounded tree.
    pub fn custom_json(op: &str, params_json: &str) -> Result<Operation, Invalid> {
        check_custom_op(op)?;
        let limits = json::Limits {
            frame_bytes: REQUEST_BYTES,
            values: MAX_PARAMS_VALUES,
            integer_chars: json::WIRE.integer_chars,
            depth: MAX_PARAMS_DEPTH,
        };
        let params = json::decode_within(params_json, limits).map_err(|broken| match broken.0 {
            "frame size" | "values" | "depth" => Invalid::ParamsTooLarge,
            _ => Invalid::ParamsNotJson,
        })?;
        Operation::custom(op, params)
    }

    /// True when this operation was constructed via `Operation::custom` or
    /// `Operation::custom_json`.
    pub fn is_custom(&self) -> bool {
        matches!(self.0, Request::Custom { .. })
    }

    /// The op of the schema, or the name of a custom op.
    pub fn name(&self) -> &str {
        match &self.0 {
            Request::Custom { op, .. } => op,
            _ => self.known().expect("a typed operation has its op"),
        }
    }

    /// The op of a typed operation; none for a custom one.
    pub(crate) fn known(&self) -> Option<&'static str> {
        Some(match &self.0 {
            Request::Custom { .. } => return None,
            Request::Prompt { .. } => "prompt",
            Request::Steer { .. } => "steer",
            Request::FollowUp { .. } => "follow_up",
            Request::Abort { .. } => "abort",
            Request::Stop { .. } => "stop",
            Request::SetModel { .. } => "set_model",
            Request::SetMode { .. } => "set_mode",
            Request::Compact { .. } => "compact",
            Request::Answer { .. } => "answer",
            Request::Start { .. } => "start",
            Request::Resume { .. } | Request::ResumeFolder { .. } => "resume",
            Request::Saved(_) => "sessions.saved",
            Request::Providers => "providers.list",
            Request::WorktreesList { .. } => "worktrees.list",
            Request::WorktreesRemove { .. } => "worktrees.remove",
            Request::GitDiff { .. } => "git.diff",
            Request::GitCommit { .. } => "git.commit",
            Request::GitPush { .. } => "git.push",
            Request::CheckpointsList { .. } => "checkpoints.list",
            Request::CheckpointsDiff { .. } => "checkpoints.diff",
            Request::CheckpointsRestore { .. } => "checkpoints.restore",
            Request::Organize { .. } => "session.organize",
            Request::RecordsSubscribe => "records.subscribe",
            Request::RecordsUnsubscribe => "records.unsubscribe",
            Request::PushRegister { .. } => "push.register",
            Request::PushUnregister { .. } => "push.unregister",
            Request::MobileManifest { .. } => "mobile.manifest",
            Request::MobileHealth { .. } => "mobile.health",
            Request::VoiceTranscribe { .. } => "voice.transcribe",
            Request::SessionsSearch { .. } => "sessions.search",
            Request::Aside { .. } => "session.aside",
            Request::Handoff { .. } => "session.handoff",
            Request::PairCreate { .. } => "pair.create",
            Request::PairList => "pair.list",
            Request::PairRevoke { .. } => "pair.revoke",
        })
    }

    /// The session that the operation names, if it names one.
    pub fn session(&self) -> Option<&str> {
        match &self.0 {
            Request::Prompt { session, .. }
            | Request::Steer { session, .. }
            | Request::FollowUp { session, .. }
            | Request::Abort { session }
            | Request::Stop { session }
            | Request::SetModel { session, .. }
            | Request::SetMode { session, .. }
            | Request::Compact { session, .. }
            | Request::Answer { session, .. }
            | Request::Organize { session, .. }
            | Request::CheckpointsList { session }
            | Request::CheckpointsDiff { session, .. }
            | Request::CheckpointsRestore { session, .. }
            | Request::Aside { session, .. }
            | Request::Handoff { session, .. } => Some(session),
            Request::Start { .. }
            | Request::Resume { .. }
            | Request::ResumeFolder { .. }
            | Request::Saved(_)
            | Request::Providers
            | Request::WorktreesList { .. }
            | Request::WorktreesRemove { .. }
            | Request::GitDiff { .. }
            | Request::GitCommit { .. }
            | Request::GitPush { .. }
            | Request::RecordsSubscribe
            | Request::RecordsUnsubscribe
            | Request::PushRegister { .. }
            | Request::PushUnregister { .. }
            | Request::MobileManifest { .. }
            | Request::MobileHealth { .. }
            | Request::VoiceTranscribe { .. }
            | Request::SessionsSearch { .. }
            | Request::PairCreate { .. }
            | Request::PairList
            | Request::PairRevoke { .. }
            | Request::Custom { .. } => None,
        }
    }

    /// The text of a `prompt`, a `steer`, or a `follow_up`, or the
    /// instructions of a `compact` when it has them.
    pub fn text(&self) -> Option<&str> {
        match &self.0 {
            Request::Prompt { text, .. }
            | Request::Steer { text, .. }
            | Request::FollowUp { text, .. } => Some(text),
            Request::Compact { text, .. } => (!text.is_empty()).then_some(text.as_str()),
            _ => None,
        }
    }

    /// The params of the schema.
    pub fn params(&self) -> Json {
        match &self.0 {
            Request::Prompt { session, text }
            | Request::Steer { session, text }
            | Request::FollowUp { session, text } => object([
                ("session", session.as_str().into()),
                ("text", text.as_str().into()),
            ]),
            Request::Abort { session } | Request::Stop { session } => {
                object([("session", session.as_str().into())])
            }
            Request::SetModel {
                session,
                model,
                effort,
            } => {
                let mut pairs: Vec<(String, Json)> = vec![
                    ("session".to_owned(), session.as_str().into()),
                    ("model".to_owned(), model.as_str().into()),
                ];
                if let Some(effort) = effort {
                    pairs.push(("effort".to_owned(), effort.as_str().into()));
                }
                Json::Object(pairs)
            }
            Request::SetMode {
                session,
                permission,
                interaction,
            } => {
                let mut pairs: Vec<(String, Json)> =
                    vec![("session".to_owned(), session.as_str().into())];
                if let Some(mode) = permission {
                    pairs.push(("permission_mode".to_owned(), mode.as_str().into()));
                }
                if let Some(mode) = interaction {
                    pairs.push(("interaction_mode".to_owned(), mode.as_str().into()));
                }
                Json::Object(pairs)
            }
            Request::Compact { session, text } => {
                let mut pairs: Vec<(String, Json)> =
                    vec![("session".to_owned(), session.as_str().into())];
                if !text.is_empty() {
                    pairs.push(("text".to_owned(), text.as_str().into()));
                }
                Json::Object(pairs)
            }
            Request::Answer {
                session,
                ask_id,
                answer,
            } => object([
                ("session", session.as_str().into()),
                ("ask_id", ask_id.as_str().into()),
                ("answer", answer.clone()),
            ]),
            Request::Start {
                cwd,
                model,
                worktree,
                permission,
                interaction,
                effort,
            } => {
                let mut pairs: Vec<(String, Json)> = vec![("cwd".to_owned(), cwd.as_str().into())];
                if let Some(model) = model {
                    pairs.push(("model".to_owned(), model.as_str().into()));
                }
                if let Some(mode) = permission {
                    pairs.push(("permission_mode".to_owned(), mode.as_str().into()));
                }
                if let Some(mode) = interaction {
                    pairs.push(("interaction_mode".to_owned(), mode.as_str().into()));
                }
                if let Some(level) = effort {
                    pairs.push(("effort".to_owned(), level.as_str().into()));
                }
                if let Some(worktree) = worktree {
                    pairs.push(("worktree".to_owned(), new_worktree(worktree)));
                }
                Json::Object(pairs)
            }
            Request::WorktreesList { cwd } => object([("cwd", cwd.as_str().into())]),
            Request::WorktreesRemove { path, force } => match force {
                false => object([("path", path.as_str().into())]),
                true => object([("path", path.as_str().into()), ("force", Json::Bool(true))]),
            },
            Request::GitDiff { cwd, scope, base } => {
                let mut pairs: Vec<(String, Json)> = vec![
                    ("cwd".to_owned(), cwd.as_str().into()),
                    ("scope".to_owned(), scope.name().into()),
                ];
                if let Some(base) = base {
                    pairs.push(("base".to_owned(), base.as_str().into()));
                }
                Json::Object(pairs)
            }
            Request::GitCommit {
                cwd,
                message,
                paths,
            } => {
                let mut pairs: Vec<(String, Json)> = vec![
                    ("cwd".to_owned(), cwd.as_str().into()),
                    ("message".to_owned(), message.as_str().into()),
                ];
                if let Some(paths) = paths {
                    let paths = paths.iter().map(|path| path.as_str().into()).collect();
                    pairs.push(("paths".to_owned(), Json::Array(paths)));
                }
                Json::Object(pairs)
            }
            Request::GitPush { cwd } => object([("cwd", cwd.as_str().into())]),
            Request::CheckpointsList { session } => object([("session", session.as_str().into())]),
            Request::CheckpointsDiff { session, from, to } => with_optional(
                vec![
                    ("session".to_owned(), session.as_str().into()),
                    ("from".to_owned(), from.as_str().into()),
                ],
                [("to", to)],
            ),
            Request::CheckpointsRestore { session, turn_id } => object([
                ("session", session.as_str().into()),
                ("turn_id", turn_id.as_str().into()),
            ]),
            Request::Resume { id } => object([("id", id.as_str().into())]),
            Request::ResumeFolder { cwd } => object([("cwd", cwd.as_str().into())]),
            Request::Saved(saved) => {
                let mut pairs: Vec<(String, Json)> = vec![];
                if let Some(cwd) = &saved.cwd {
                    pairs.push(("cwd".to_owned(), cwd.as_str().into()));
                }
                if let Some(after) = &saved.after {
                    pairs.push(("after".to_owned(), after.as_str().into()));
                }
                if let Some(limit) = saved.limit {
                    pairs.push(("limit".to_owned(), limit.into()));
                }
                Json::Object(pairs)
            }
            Request::Organize { session, action } => {
                let mut pairs: Vec<(String, Json)> = vec![
                    ("session".to_owned(), session.as_str().into()),
                    ("action".to_owned(), action.name().into()),
                ];
                match action {
                    Organize::Snooze(at) => pairs.push(("snoozed_until".to_owned(), (*at).into())),
                    Organize::MarkRead(Some(seq)) => pairs.push(("seq".to_owned(), (*seq).into())),
                    _ => {}
                }
                Json::Object(pairs)
            }
            Request::PushRegister {
                device,
                token,
                platform,
            } => object([
                ("device_id", device.as_str().into()),
                ("token", token.as_str().into()),
                ("platform", platform.as_str().into()),
            ]),
            Request::PushUnregister { device } => object([("device_id", device.as_str().into())]),
            Request::MobileManifest { platform } => {
                object([("platform", platform.as_str().into())])
            }
            Request::MobileHealth { version, status } => object([
                ("version", version.as_str().into()),
                ("status", status.as_str().into()),
            ]),
            Request::VoiceTranscribe { audio, options } => {
                let mut pairs: Vec<(String, Json)> =
                    vec![("audio".to_owned(), audio.as_str().into())];
                for (key, value) in [
                    ("mime", &options.mime),
                    ("language", &options.language),
                    ("draft", &options.draft),
                    ("cleanup_model", &options.cleanup_model),
                ] {
                    if let Some(value) = value {
                        pairs.push((key.to_owned(), value.as_str().into()));
                    }
                }
                Json::Object(pairs)
            }
            Request::SessionsSearch { query, cwd, limit } => {
                let mut pairs: Vec<(String, Json)> =
                    vec![("query".to_owned(), query.as_str().into())];
                if let Some(cwd) = cwd {
                    pairs.push(("cwd".to_owned(), cwd.as_str().into()));
                }
                if let Some(limit) = limit {
                    pairs.push(("limit".to_owned(), (*limit).into()));
                }
                Json::Object(pairs)
            }
            Request::Aside {
                session,
                text,
                model,
            } => with_optional(
                vec![
                    ("session".to_owned(), session.as_str().into()),
                    ("text".to_owned(), text.as_str().into()),
                ],
                [("model", model)],
            ),
            Request::Handoff {
                session,
                goal,
                model,
            } => with_optional(
                vec![("session".to_owned(), session.as_str().into())],
                [("goal", goal), ("model", model)],
            ),
            Request::PairCreate { kind, name } | Request::PairRevoke { kind, name } => object([
                ("kind", kind.as_str().into()),
                ("name", name.as_str().into()),
            ]),
            Request::Providers
            | Request::RecordsSubscribe
            | Request::RecordsUnsubscribe
            | Request::PairList => object([]),
            Request::Custom { params, .. } => params.clone(),
        }
    }
}

/// The deadline of the server for `op` from its `req`, or none for an op that
/// the server does not bound (`docs/features/wire-protocol.md`,
/// "Deadlines"). The core keeps no timer: the host shows it with the request
/// (`client::Client::outstanding`). A `sessions.saved` of a session under a
/// Hub takes 15,000 ms, so that is the bound the client knows.
pub fn deadline(op: &str) -> Option<Duration> {
    let ms = match op {
        // The open of a session waits for its file, so the server gives it no
        // fixed deadline (#834).
        "start" | "resume" => return None,
        "abort" => 46_000,
        "stop" => 77_000,
        "sessions.saved" => 15_000,
        "worktrees.list" => 30_000,
        "worktrees.remove" => 95_000,
        "git.diff" => 65_000,
        "git.commit" => 95_000,
        "git.push" => 80_000,
        "checkpoints.list" => 70_000,
        "checkpoints.diff" => 160_000,
        "checkpoints.restore" => 220_000,
        "voice.transcribe" => 155_000,
        "session.aside" | "session.handoff" => 35_000,
        "subscribe" => 5_000,
        _ => 6_000,
    };
    Some(Duration::from_millis(ms))
}

/// The check of an answer, as `Helyx.Session.check_answer/1` makes it: a JSON
/// object whose encode is at most `MAX_ANSWER_BYTES`, whose raw texts are the
/// JSON of the wire, and no integer over 100 digits. The size comes first, so
/// a value over the bound is refused before its texts are read.
fn check_answer(answer: &Json) -> Result<(), Invalid> {
    if !matches!(answer, Json::Object(_)) {
        return Err(Invalid::AnswerNotObject);
    }
    check_texts(answer)?;
    let bytes = ui_block::size(answer).map_err(|_| Invalid::AnswerNotJson)?;
    if bytes > MAX_ANSWER_BYTES {
        return Err(Invalid::AnswerTooLarge);
    }
    Ok(())
}

fn check_texts(value: &Json) -> Result<(), Invalid> {
    match value {
        Json::Null | Json::Bool(_) | Json::String(_) => Ok(()),
        Json::Number(text) => {
            match json::decode(text) {
                Ok(Json::Number(_)) => {}
                _ => return Err(Invalid::AnswerNotJson),
            }
            let digits = text.strip_prefix('-').unwrap_or(text);
            if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
                return Err(Invalid::AnswerNumber);
            }
            Ok(())
        }
        Json::Array(items) => items.iter().try_for_each(check_texts),
        Json::Object(pairs) => pairs.iter().try_for_each(|(_, value)| check_texts(value)),
    }
}

/// The check of the params of a custom op `op`, at the bounds that the
/// server decodes a request within (`docs/features/wire-protocol.md`,
/// "Bounds"): a JSON object whose `req` frame is at most `REQUEST_BYTES`
/// with the longest request id, of at most `MAX_PARAMS_VALUES` values, nested
/// at most `MAX_PARAMS_DEPTH` deep, whose numbers are JSON. The values come
/// first, so the size is counted of a value within its bounds. The encode
/// writes each number again in at most 25 characters, so none passes the
/// `integer_chars` of the wire.
fn check_custom_op(op: &str) -> Result<(), Invalid> {
    let name = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    if op.is_empty() || op.len() > MAX_OP_BYTES || !op.bytes().all(name) {
        return Err(Invalid::Op);
    }
    if STREAM_OPS.contains(&op) {
        return Err(Invalid::OpSubscription);
    }
    Ok(())
}

fn check_params(op: &str, params: &Json) -> Result<(), Invalid> {
    if !matches!(params, Json::Object(_)) {
        return Err(Invalid::ParamsNotObject);
    }
    let mut values = 0;
    check_param(params, 1, &mut values)?;
    let around = object([
        ("type", "req".into()),
        ("id", u64::MAX.to_string().as_str().into()),
        ("op", op.into()),
        ("params", Json::Null),
    ]);
    let around = around.encode().len() - "null".len();
    let bytes = ui_block::size(params).map_err(|_| Invalid::ParamsNotJson)?;
    if around + bytes > REQUEST_BYTES {
        return Err(Invalid::ParamsTooLarge);
    }
    Ok(())
}

fn check_param(value: &Json, depth: usize, values: &mut usize) -> Result<(), Invalid> {
    *values += 1;
    if *values > MAX_PARAMS_VALUES || depth > MAX_PARAMS_DEPTH {
        return Err(Invalid::ParamsTooLarge);
    }
    match value {
        // The size check encodes each number, and refuses one that is not JSON.
        Json::Null | Json::Bool(_) | Json::String(_) | Json::Number(_) => Ok(()),
        Json::Array(items) => items
            .iter()
            .try_for_each(|item| check_param(item, depth + 1, values)),
        Json::Object(pairs) => pairs.iter().try_for_each(|(_, item)| {
            // The key counts one value, as the server counts it.
            *values += 1;
            check_param(item, depth + 1, values)
        }),
    }
}

/// One item of the answer of a `form`, in the order of its question
/// (`docs/features/ui-blocks.md`): the labels that the user picked, and the
/// text of the Other line, or none.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FormAnswer {
    pub selected: Vec<String>,
    pub other: Option<String>,
}

/// One item of the answer of a `form`, as `form_answer` writes it: an item
/// with no `selected` and no `other` leaves both keys out.
pub fn form_answer_item(item: &FormAnswer) -> Json {
    let mut pairs: Vec<(String, Json)> = vec![];
    if !item.selected.is_empty() {
        pairs.push((
            "selected".to_owned(),
            Json::Array(
                item.selected
                    .iter()
                    .map(|label| label.as_str().into())
                    .collect(),
            ),
        ));
    }
    if let Some(other) = item.other.as_deref().filter(|text| !text.is_empty()) {
        pairs.push(("other".to_owned(), other.into()));
    }
    Json::Object(pairs)
}

/// The answer of a `form`: `{"answers": [{"selected": [...], "other": ...}]}`.
pub fn form_answer(items: &[FormAnswer]) -> Json {
    object([(
        "answers",
        Json::Array(items.iter().map(form_answer_item).collect()),
    )])
}

/// The answer of an `approval`: `{"decision": "allow"}` or
/// `{"decision": "deny"}`.
pub fn approval_answer(allow: bool) -> Json {
    object([("decision", if allow { "allow" } else { "deny" }.into())])
}

fn message(text: &str) -> Result<(), Invalid> {
    if text.len() > MAX_TEXT_BYTES {
        return Err(Invalid::TextTooLarge);
    }
    Ok(())
}

/// The check of a model ref, as `Helyx.ModelRef.parse/1` makes it: at most
/// `MAX_MODEL_BYTES` bytes, a provider and a model of at least one character
/// around the first `/`, and no whitespace and no control character. The
/// server also refuses the wider Unicode category C, which the standard
/// library has no table for, and answers `invalid_model_ref`; this check
/// catches the mistake of a person before the round trip.
fn model_ref(model: &str) -> Result<(), Invalid> {
    let (provider, rest) = model.split_once('/').ok_or(Invalid::ModelRef)?;
    let valid = model.len() <= MAX_MODEL_BYTES
        && !provider.is_empty()
        && !rest.is_empty()
        && !model.chars().any(|c| c.is_whitespace() || c.is_control());
    if valid {
        Ok(())
    } else {
        Err(Invalid::ModelRef)
    }
}

fn effort_level(effort: &str) -> Result<(), Invalid> {
    let valid = (1..=MAX_EFFORT_BYTES).contains(&effort.len())
        && effort
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-');
    if valid { Ok(()) } else { Err(Invalid::Effort) }
}

fn new_worktree(worktree: &NewWorktree) -> Json {
    let mut pairs: Vec<(String, Json)> =
        vec![("branch".to_owned(), worktree.branch.as_str().into())];
    if let Some(base) = &worktree.base {
        pairs.push(("base".to_owned(), base.as_str().into()));
    }
    if worktree.start_from_origin {
        pairs.push(("start_from_origin".to_owned(), Json::Bool(true)));
    }
    Json::Object(pairs)
}

/// The check of the branch name of `Helyx.Worktree`; git checks the rest.
fn branch(name: &str) -> Result<(), Invalid> {
    let bytes = name.as_bytes();
    let valid = (1..=MAX_BRANCH_BYTES).contains(&bytes.len())
        && bytes[0].is_ascii_lowercase() | bytes[0].is_ascii_digit()
        && bytes.iter().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || b"._/-".contains(byte)
        })
        && !name.contains("..");
    if valid { Ok(()) } else { Err(Invalid::Branch) }
}

fn commit(base: &str) -> Result<(), Invalid> {
    let valid = !base.is_empty()
        && base.len() <= MAX_BASE_BYTES
        && !base.starts_with('-')
        && !base.contains('\0');
    if valid { Ok(()) } else { Err(Invalid::Base) }
}

fn aside_text(text: &str) -> Result<(), Invalid> {
    if text.len() > MAX_ASIDE_BYTES {
        return Err(Invalid::AsideTooLarge);
    }
    Ok(())
}

/// `pairs`, then each optional string that is present.
fn with_optional<const N: usize>(
    mut pairs: Vec<(String, Json)>,
    optional: [(&str, &Option<String>); N],
) -> Json {
    for (key, value) in optional {
        if let Some(value) = value {
            pairs.push((key.to_owned(), value.as_str().into()));
        }
    }
    Json::Object(pairs)
}

/// A checkpoint of `session`: a turn id, or a full ref of the session.
fn checkpoint(session: &str, checkpoint: &str) -> Result<(), Invalid> {
    let own = match checkpoint.strip_prefix(CHECKPOINT_PREFIX) {
        Some(rest) => rest
            .strip_prefix(session)
            .is_some_and(|turn| turn.starts_with('/')),
        None => !checkpoint.is_empty(),
    };
    if own {
        Ok(())
    } else {
        Err(Invalid::Checkpoint)
    }
}

/// The check of a peer name, as `Pairing.name?/1` makes it.
fn peer_name(name: &str) -> Result<(), Invalid> {
    let valid = (1..=MAX_PEER_NAME_BYTES).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
    if valid {
        Ok(())
    } else {
        Err(Invalid::PeerName)
    }
}

fn folder(cwd: &str) -> Result<(), Invalid> {
    if cwd.len() > MAX_CWD_BYTES {
        return Err(Invalid::CwdTooLarge);
    }
    Ok(())
}
