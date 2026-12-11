//! The pure half of the bridge: the serializable snapshot that the webview
//! draws, the bridge state that the Tauri commands share, and the helpers of
//! the host (paths, the server file, large pastes). It holds no Tauri type,
//! so it compiles and its tests run on every platform.

use helyx_client_core::fold::State as SessionState;
use helyx_client_core::frame::{
    CheckpointInfo, GitFile, LiveSession, ModelInfo, PairedPeer, Provider, Reply, SavedSession,
    SearchHit, Worktree,
};
use helyx_client_core::json::Json;
use helyx_client_core::message::{Block, Message, Role};
use helyx_client_core::operation::{InteractionMode, Operation, PermissionMode};
use helyx_client_core::records::{InboxState, ParentKind, Record, Status};
use helyx_client_net::send::{SendId, SendOutcome};
use helyx_client_net::{Command, RequestLine, RequestState, Server, Shared};
use serde::Serialize;
use std::collections::{BTreeMap, VecDeque};
use std::ffi::OsString;
use std::fs::{DirBuilder, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// The provider that a test server registers; the app never offers it.
pub const HIDDEN_PROVIDER: &str = "fake";
/// The bytes of the server file.
pub const MAX_SERVER_FILE_BYTES: u64 = 4_096;
/// The replies that the bridge keeps for the webview, oldest first.
const MAX_REPLIES: usize = 64;
/// The send outcomes that the bridge keeps; the lowest send drops first.
const MAX_OUTCOMES: usize = 256;

// ---------------------------------------------------------------------------
// The snapshot
// ---------------------------------------------------------------------------

/// What the webview draws: one read of the bridge and of the network state.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSnapshot {
    /// Goes up with each change that the network thread reports.
    pub revision: u64,
    pub data_dir: String,
    /// The folder of `helyx code [dir]`, for the New Thread stage.
    pub initial_cwd: Option<String>,
    /// One line of the state of the connection.
    pub connection: String,
    /// The connection has the records feed of a Hub: `records` is the list.
    /// Otherwise the list is `live` and `saved`.
    pub has_records: bool,
    pub followed: Option<String>,
    pub providers: Vec<ProviderView>,
    pub records: Vec<RecordView>,
    pub live: Vec<LiveView>,
    pub saved: Vec<SavedView>,
    pub saved_next: Option<String>,
    pub worktrees: Vec<WorktreeView>,
    pub requests: Vec<RequestView>,
    /// The outcome of each numbered send that a command returned.
    pub outcomes: Vec<OutcomeView>,
    /// The replies of the git and helper ops, oldest first, each with a `seq`
    /// that goes up, so the webview takes each one once.
    pub replies: Vec<ReplyEntry>,
    /// The followed session, as the client folds it.
    pub session: Option<SessionView>,
}

/// A provider plugin and its models.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderView {
    pub id: String,
    pub harness: bool,
    pub available: bool,
    pub models: Vec<String>,
    /// The facts of each of `models`; empty from a server that sends none.
    pub model_info: Vec<ModelInfoView>,
}

/// The facts of one model: its name, billing, context window, and efforts.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelInfoView {
    pub id: String,
    pub display_name: String,
    /// `"subscription"` or `"api"`.
    pub billing: &'static str,
    pub context_window: Option<u64>,
    pub effort_levels: Vec<String>,
    pub default_effort: Option<String>,
}

impl ModelInfoView {
    fn new(info: &ModelInfo) -> ModelInfoView {
        ModelInfoView {
            id: info.id.clone(),
            display_name: info.display_name.clone(),
            billing: if info.subscription {
                "subscription"
            } else {
                "api"
            },
            context_window: info.context_window,
            effort_levels: info.effort_levels.clone(),
            default_effort: info.default_effort.clone(),
        }
    }
}

impl ProviderView {
    /// The providers that the app offers: all but `HIDDEN_PROVIDER`.
    pub fn visible(providers: &[Provider]) -> Vec<ProviderView> {
        (providers.iter())
            .filter(|provider| provider.id != HIDDEN_PROVIDER)
            .map(|provider| ProviderView {
                id: provider.id.clone(),
                harness: provider.harness,
                available: provider.available,
                models: provider.models.clone(),
                model_info: provider.model_info.iter().map(ModelInfoView::new).collect(),
            })
            .collect()
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordView {
    pub session: String,
    pub owner: String,
    pub project: Option<String>,
    pub title: String,
    pub labels: Vec<String>,
    pub cwd: String,
    pub model: String,
    pub prompt: String,
    pub created_at: u64,
    pub updated_at: u64,
    pub active_at: u64,
    pub archived: bool,
    /// `idle`, `running`, `waiting`, or `stopped`.
    pub status: &'static str,
    pub parent: Option<ParentView>,
    pub inbox: InboxView,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ParentView {
    pub session: String,
    /// `child` or `thread`.
    pub kind: &'static str,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InboxView {
    pub pinned: bool,
    pub snoozed_until: Option<u64>,
    pub settled_at: Option<u64>,
    pub archived_at: Option<u64>,
    pub unread: bool,
    /// `working`, `waiting`, `active`, `settled`, or `archived`.
    pub state: &'static str,
}

impl From<&Record> for RecordView {
    fn from(record: &Record) -> RecordView {
        RecordView {
            session: record.session.clone(),
            owner: record.owner.name.clone(),
            project: record.project.clone(),
            title: record.title.clone(),
            labels: record.labels.clone(),
            cwd: record.cwd.clone(),
            model: record.model.clone(),
            prompt: record.prompt.clone(),
            created_at: record.created_at,
            updated_at: record.updated_at,
            active_at: record.active_at,
            archived: record.archived,
            status: match record.status {
                Status::Idle => "idle",
                Status::Running => "running",
                Status::Waiting => "waiting",
                Status::Stopped => "stopped",
            },
            parent: record.parent.as_ref().map(|parent| ParentView {
                session: parent.session.clone(),
                kind: match parent.kind {
                    ParentKind::Child => "child",
                    ParentKind::Thread => "thread",
                },
            }),
            inbox: InboxView {
                pinned: record.inbox.pinned,
                snoozed_until: record.inbox.snoozed_until,
                settled_at: record.inbox.settled_at,
                archived_at: record.inbox.archived_at,
                unread: record.inbox.unread,
                state: match record.inbox.state {
                    InboxState::Working => "working",
                    InboxState::Waiting => "waiting",
                    InboxState::Active => "active",
                    InboxState::Settled => "settled",
                    InboxState::Archived => "archived",
                },
            },
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveView {
    pub id: String,
    pub cwd: String,
    pub model: String,
    pub running: bool,
}

impl From<&LiveSession> for LiveView {
    fn from(live: &LiveSession) -> LiveView {
        LiveView {
            id: live.id.clone(),
            cwd: live.cwd.clone(),
            model: live.model.clone(),
            running: live.running,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedView {
    pub id: String,
    pub cwd: String,
    pub model: String,
    pub mtime: u64,
    pub prompt: String,
}

impl From<&SavedSession> for SavedView {
    fn from(saved: &SavedSession) -> SavedView {
        SavedView {
            id: saved.id.clone(),
            cwd: saved.cwd.clone(),
            model: saved.model.clone(),
            mtime: saved.mtime,
            prompt: saved.prompt.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeView {
    pub path: String,
    pub branch: Option<String>,
    pub head: Option<String>,
    pub dirty: u64,
    pub ahead: Option<u64>,
    pub behind: Option<u64>,
}

impl From<&Worktree> for WorktreeView {
    fn from(worktree: &Worktree) -> WorktreeView {
        WorktreeView {
            path: worktree.path.clone(),
            branch: worktree.branch.clone(),
            head: worktree.head.clone(),
            dirty: worktree.dirty,
            ahead: worktree.ahead,
            behind: worktree.behind,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RequestView {
    pub op: &'static str,
    pub label: String,
    /// `pending`, `ok`, `error`, or `unknown`.
    pub state: &'static str,
    /// The line of the request, for a person.
    pub text: String,
    pub send: Option<SendId>,
}

impl From<&RequestLine> for RequestView {
    fn from(line: &RequestLine) -> RequestView {
        RequestView {
            op: line.op,
            label: line.label.clone(),
            state: match line.state {
                RequestState::Pending => "pending",
                RequestState::Ok => "ok",
                RequestState::Error { .. } => "error",
                RequestState::Unknown => "unknown",
            },
            text: line.text(),
            send: line.send,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OutcomeView {
    pub send: SendId,
    /// `pending`, `ok`, or `failed`.
    pub state: &'static str,
    pub reason: Option<String>,
}

impl OutcomeView {
    fn of(send: SendId, outcome: SendOutcome) -> OutcomeView {
        let (state, reason) = match outcome {
            SendOutcome::Pending => ("pending", None),
            SendOutcome::Ok => ("ok", None),
            SendOutcome::Failed(reason) => ("failed", Some(reason)),
        };
        OutcomeView {
            send,
            state,
            reason,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplyEntry {
    pub seq: u64,
    #[serde(flatten)]
    pub reply: ReplyView,
}

/// A reply of a git or helper op, tagged by `kind`.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(
    tag = "kind",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
pub enum ReplyView {
    GitDiff {
        diff: String,
        truncated: bool,
        files: Vec<GitFileView>,
    },
    GitCommit {
        sha: String,
    },
    GitPush {
        output: String,
    },
    Aside {
        text: String,
    },
    Handoff {
        prompt: String,
        source_session: String,
    },
    SessionsSearch {
        hits: Vec<SearchHitView>,
    },
    Transcript {
        text: String,
    },
    CheckpointsList {
        checkpoints: Vec<CheckpointView>,
    },
    CheckpointsDiff {
        diff: String,
        truncated: bool,
    },
    CheckpointsRestore {
        turn_id: String,
    },
    PairCreated {
        link: String,
        expires_ms: u64,
    },
    PairList {
        peers: Vec<PeerView>,
    },
    PairRevoked,
}

impl ReplyView {
    /// The view of a reply that the webview shows; none for the others.
    pub fn of(reply: Reply) -> Option<ReplyView> {
        Some(match reply {
            Reply::GitDiff {
                diff,
                truncated,
                files,
            } => ReplyView::GitDiff {
                diff,
                truncated,
                files: files.iter().map(GitFileView::from).collect(),
            },
            Reply::GitCommit(sha) => ReplyView::GitCommit { sha },
            Reply::GitPush(output) => ReplyView::GitPush { output },
            Reply::Aside(text) => ReplyView::Aside { text },
            Reply::Handoff {
                prompt,
                source_session,
            } => ReplyView::Handoff {
                prompt,
                source_session,
            },
            Reply::SessionsSearch(hits) => ReplyView::SessionsSearch {
                hits: hits.iter().map(SearchHitView::from).collect(),
            },
            Reply::Transcript(text) => ReplyView::Transcript { text },
            Reply::CheckpointsList(list) => ReplyView::CheckpointsList {
                checkpoints: list.iter().map(CheckpointView::from).collect(),
            },
            Reply::CheckpointsDiff { diff, truncated } => {
                ReplyView::CheckpointsDiff { diff, truncated }
            }
            Reply::CheckpointsRestore { turn_id } => ReplyView::CheckpointsRestore { turn_id },
            Reply::PairCreated { link, expires_ms } => ReplyView::PairCreated { link, expires_ms },
            Reply::PairList { peers } => ReplyView::PairList {
                peers: peers.iter().map(PeerView::from).collect(),
            },
            Reply::PairRevoked => ReplyView::PairRevoked,
            _ => return None,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitFileView {
    pub path: String,
    pub status: String,
    pub added: Option<u64>,
    pub removed: Option<u64>,
}

impl From<&GitFile> for GitFileView {
    fn from(file: &GitFile) -> GitFileView {
        GitFileView {
            path: file.path.clone(),
            status: file.status.clone(),
            added: file.added,
            removed: file.removed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchHitView {
    pub id: String,
    pub cwd: String,
    pub model: String,
    pub mtime: u64,
    pub snippet: String,
}

impl From<&SearchHit> for SearchHitView {
    fn from(hit: &SearchHit) -> SearchHitView {
        SearchHitView {
            id: hit.id.clone(),
            cwd: hit.cwd.clone(),
            model: hit.model.clone(),
            mtime: hit.mtime,
            snippet: hit.snippet.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CheckpointView {
    pub turn_id: String,
    pub ref_name: String,
    pub sha: String,
    pub created_at: u64,
}

impl From<&CheckpointInfo> for CheckpointView {
    fn from(info: &CheckpointInfo) -> CheckpointView {
        CheckpointView {
            turn_id: info.turn_id.clone(),
            ref_name: info.ref_name.clone(),
            sha: info.sha.clone(),
            created_at: info.created_at,
        }
    }
}

/// A paired peer of `pair.list`; `created_at` is in POSIX seconds.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PeerView {
    pub kind: String,
    pub name: String,
    pub created_at: u64,
    pub connected: bool,
}

impl From<&PairedPeer> for PeerView {
    fn from(peer: &PairedPeer) -> PeerView {
        PeerView {
            kind: peer.kind.clone(),
            name: peer.name.clone(),
            created_at: peer.created_at,
            connected: peer.connected,
        }
    }
}

/// The followed session, as the client folds it.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionView {
    pub id: String,
    pub model: String,
    pub running: bool,
    /// Older messages exist on the server.
    pub more: bool,
    /// `done`, `aborted`, or `error: <text>` of the last turn.
    pub outcome: Option<String>,
    pub asks: Vec<AskView>,
    pub messages: Vec<MessageView>,
    pub partial: Option<MessageView>,
    pub notices: Vec<String>,
    pub ui_blocks: Vec<UiBlockView>,
    pub queue: QueueView,
    pub usage: UsageView,
}

impl SessionView {
    pub fn of(id: &str, state: &SessionState) -> SessionView {
        use helyx_client_core::event::TurnOutcome;
        SessionView {
            id: id.to_owned(),
            model: state.model.clone(),
            running: state.running,
            more: state.more,
            outcome: state.outcome.as_ref().map(|outcome| match outcome {
                TurnOutcome::Done => "done".to_owned(),
                TurnOutcome::Aborted => "aborted".to_owned(),
                TurnOutcome::Error(text) => format!("error: {text}"),
            }),
            asks: (state.asks.iter())
                .map(|ask| AskView {
                    ask_id: ask.ask_id.clone(),
                    call_id: ask.call_id.clone(),
                    tool: ask.tool.clone(),
                    request: ask.request.clone(),
                })
                .collect(),
            messages: state.messages.iter().map(MessageView::from).collect(),
            partial: state.partial.as_ref().map(MessageView::from),
            notices: state.notices.clone(),
            ui_blocks: (state.ui_blocks.iter())
                .map(|shown| UiBlockView {
                    call_id: shown.call_id.clone(),
                    key: shown.key.clone(),
                    block: shown.block.clone(),
                })
                .collect(),
            queue: QueueView {
                steers: state.queue.steers,
                follow_ups: state.queue.follow_ups,
                running: state.queue.running,
                held: state.queue.held,
                waiting: state.queue.waiting,
            },
            usage: UsageView {
                input: state.usage.input,
                output: state.usage.output,
                cache_read: state.usage.cache_read,
                cache_write: state.usage.cache_write,
                cost: state.usage.cost,
                context_tokens: state.context.as_ref().and_then(|context| context.tokens),
                context_window: state.context.as_ref().and_then(|context| context.window),
            },
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AskView {
    pub ask_id: String,
    pub call_id: String,
    pub tool: String,
    pub request: Json,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UiBlockView {
    pub call_id: Option<String>,
    pub key: String,
    pub block: Json,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QueueView {
    pub steers: u64,
    pub follow_ups: u64,
    pub running: u64,
    pub held: u64,
    pub waiting: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageView {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    pub cost: Option<f64>,
    pub context_tokens: Option<u64>,
    pub context_window: Option<u64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageView {
    pub id: String,
    /// `user`, `assistant`, or `tool_result`.
    pub role: &'static str,
    pub content: Vec<BlockView>,
    pub model: Option<String>,
    pub stop_reason: Option<String>,
    pub tool_call_id: Option<String>,
    pub tool_name: Option<String>,
    pub is_error: bool,
    pub ui_blocks: Vec<Json>,
}

impl From<&Message> for MessageView {
    fn from(message: &Message) -> MessageView {
        MessageView {
            id: message.id.clone(),
            role: match message.role {
                Role::User => "user",
                Role::Assistant => "assistant",
                Role::ToolResult => "tool_result",
            },
            content: message.content.iter().map(BlockView::from).collect(),
            model: message.model.clone(),
            stop_reason: message.stop_reason.clone(),
            tool_call_id: message.tool_call_id.clone(),
            tool_name: message.tool_name.clone(),
            is_error: message.is_error,
            ui_blocks: message.ui_blocks.clone(),
        }
    }
}

/// A block of a message, tagged by `type`.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum BlockView {
    Text {
        text: String,
    },
    Thinking {
        text: String,
    },
    ToolCall {
        id: String,
        name: String,
        arguments: Json,
    },
    Unknown {
        kind: String,
    },
}

impl From<&Block> for BlockView {
    fn from(block: &Block) -> BlockView {
        match block {
            Block::Text(text) => BlockView::Text { text: text.clone() },
            Block::Thinking(text) => BlockView::Thinking { text: text.clone() },
            Block::ToolCall {
                id,
                name,
                arguments,
            } => BlockView::ToolCall {
                id: id.clone(),
                name: name.clone(),
                arguments: arguments.clone(),
            },
            Block::Unknown(kind) => BlockView::Unknown { kind: kind.clone() },
        }
    }
}

// ---------------------------------------------------------------------------
// The bridge state
// ---------------------------------------------------------------------------

/// What a start waits to send once the server made its session: the modes,
/// then the first prompt. The wire `start` takes neither.
#[derive(Debug, Clone, PartialEq)]
pub struct StartFollowUp {
    pub send: SendId,
    /// The session that the host followed before the start.
    pub before: Option<String>,
    pub permission: Option<PermissionMode>,
    pub interaction: Option<InteractionMode>,
    pub prompt: Option<String>,
}

/// The state of the bridge that outlives one read of `Shared`: the send
/// numbers, the outcomes and replies that it drained, and the start that
/// waits for its session. Lock it before `Shared`, never after.
#[derive(Debug)]
pub struct Bridge {
    pub data_dir: PathBuf,
    pub initial_cwd: Option<PathBuf>,
    revision: u64,
    next_send: SendId,
    next_seq: u64,
    outcomes: BTreeMap<SendId, OutcomeView>,
    replies: VecDeque<ReplyEntry>,
    start: Option<StartFollowUp>,
}

impl Bridge {
    pub fn new(data_dir: PathBuf, initial_cwd: Option<PathBuf>) -> Bridge {
        Bridge {
            data_dir,
            initial_cwd,
            revision: 0,
            next_send: 1,
            next_seq: 1,
            outcomes: BTreeMap::new(),
            replies: VecDeque::new(),
            start: None,
        }
    }

    /// A new send number.
    pub fn send_id(&mut self) -> SendId {
        let send = self.next_send;
        self.next_send += 1;
        send
    }

    /// The network state changed: the revision goes up.
    pub fn changed(&mut self) -> u64 {
        self.revision += 1;
        self.revision
    }

    /// Waits for the session of the start `follow_up.send`; a start before it
    /// that still waits is dropped.
    pub fn wait_for_start(&mut self, follow_up: StartFollowUp) {
        self.start = Some(follow_up);
    }

    /// Drains the outcomes and replies of `shared` into the bridge, and gives
    /// the commands of a start whose session came.
    pub fn absorb(&mut self, shared: &mut Shared) -> Vec<Command> {
        for (send, outcome) in shared.outcomes.drain(..) {
            self.outcomes.insert(send, OutcomeView::of(send, outcome));
        }
        while self.outcomes.len() > MAX_OUTCOMES {
            self.outcomes.pop_first();
        }
        let replies: Vec<Reply> = shared
            .git
            .drain(..)
            .chain(shared.replies.drain(..))
            .collect();
        for reply in replies.into_iter().filter_map(ReplyView::of) {
            self.replies.push_back(ReplyEntry {
                seq: self.next_seq,
                reply,
            });
            self.next_seq += 1;
        }
        while self.replies.len() > MAX_REPLIES {
            self.replies.pop_front();
        }
        self.start_follow_ups(shared.followed.as_deref())
    }

    fn start_follow_ups(&mut self, followed: Option<&str>) -> Vec<Command> {
        let Some(start) = &self.start else {
            return vec![];
        };
        match self.outcomes.get(&start.send).map(|outcome| outcome.state) {
            Some("failed") => {
                self.start = None;
                vec![]
            }
            Some("ok") if followed.is_some() && followed != start.before.as_deref() => {
                let start = self.start.take().expect("a start waits");
                let session = followed.expect("a followed session");
                follow_up_commands(session, start)
            }
            _ => vec![],
        }
    }

    /// The snapshot of the bridge and of `shared`, after `absorb`.
    pub fn snapshot(&self, shared: &Shared) -> AppSnapshot {
        let session = (shared.followed.as_deref()).and_then(|id| {
            let state = shared.client.state(id)?;
            Some(SessionView::of(id, state))
        });
        AppSnapshot {
            revision: self.revision,
            data_dir: self.data_dir.display().to_string(),
            initial_cwd: self
                .initial_cwd
                .as_ref()
                .map(|cwd| cwd.display().to_string()),
            connection: shared.line.clone(),
            has_records: shared.records,
            followed: shared.followed.clone(),
            providers: ProviderView::visible(&shared.providers),
            records: (shared.client.records().rows().iter())
                .map(RecordView::from)
                .collect(),
            live: shared.live.iter().map(LiveView::from).collect(),
            saved: shared.saved.iter().map(SavedView::from).collect(),
            saved_next: shared.saved_next.clone(),
            worktrees: shared.worktrees.iter().map(WorktreeView::from).collect(),
            requests: shared.requests.iter().map(RequestView::from).collect(),
            outcomes: self.outcomes.values().cloned().collect(),
            replies: self.replies.iter().cloned().collect(),
            session,
        }
    }
}

/// The commands that follow a start in the session `session`: the modes,
/// then the prompt. They carry no send number: a failure shows as the line of
/// its request.
fn follow_up_commands(session: &str, start: StartFollowUp) -> Vec<Command> {
    let mut operations = vec![];
    if start.permission.is_some() || start.interaction.is_some() {
        operations.push(Operation::set_mode(
            session,
            start.permission,
            start.interaction,
        ));
    }
    if let Some(prompt) = start.prompt.filter(|prompt| !prompt.trim().is_empty())
        && let Ok(operation) = Operation::prompt(session, &prompt)
    {
        operations.push(operation);
    }
    (operations.into_iter())
        .map(|operation| Command::Operation {
            send: None,
            operation,
        })
        .collect()
}

// ---------------------------------------------------------------------------
// The paths of the host
// ---------------------------------------------------------------------------

/// The data folder of the server: the first argument (as `helyx code` gives
/// it), else `$HELYX_DATA_DIR`, else `~/.helyx/sessions`.
pub fn resolve_data_dir(
    arg: Option<OsString>,
    env: Option<OsString>,
    home: Option<OsString>,
) -> Option<PathBuf> {
    let given =
        |value: Option<OsString>| value.filter(|value| !value.is_empty()).map(PathBuf::from);
    given(arg)
        .or_else(|| given(env))
        .or_else(|| given(home).map(|home| home.join(".helyx/sessions")))
}

/// The folder that the New Thread stage starts in: `$HELYX_INITIAL_CWD`, as
/// `helyx code [dir]` sets it, else the current directory. A folder that is
/// not a directory, and the root that Finder launches an app in, are none.
pub fn resolve_initial_cwd() -> Option<PathBuf> {
    initial_cwd(
        std::env::var_os("HELYX_INITIAL_CWD"),
        std::env::current_dir().ok(),
    )
}

fn initial_cwd(env: Option<OsString>, current: Option<PathBuf>) -> Option<PathBuf> {
    let usable = |path: &PathBuf| path.is_dir() && path.parent().is_some();
    (env.filter(|value| !value.is_empty()).map(PathBuf::from))
        .filter(usable)
        .or_else(|| current.filter(usable))
}

/// The `PATH` of a login shell `shell`. An app that Finder or the Dock
/// launches gets the short `PATH` of launchd, without Homebrew or the tools
/// of the user. None when the shell fails or prints no usable `PATH`.
pub fn resolve_login_path(shell: &Path) -> Option<String> {
    let output = std::process::Command::new(shell)
        .args(["-l", "-c", "printf '%s' \"$PATH\""])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    login_path(&output.stdout)
}

fn login_path(stdout: &[u8]) -> Option<String> {
    let path = std::str::from_utf8(stdout).ok()?.trim();
    let usable =
        path.split(':').any(|dir| dir.starts_with('/')) && !path.contains(['\n', '\r', '\0']);
    usable.then(|| path.to_owned())
}

// ---------------------------------------------------------------------------
// The server file
// ---------------------------------------------------------------------------

/// The server of the data folder `dir`, from `<dir>/server.json`
/// (`docs/features/tui-attach.md`): a regular file of at most 4,096 bytes, a
/// JSON object with `address` an IP address, `port` from 1 to 65535, and
/// `token` a string. A data folder that its group or other users can write is
/// refused: such a user could send the prompts of the user to another server.
pub fn read_local_server(dir: &Path) -> Result<Server, String> {
    let shown = dir.display();
    let meta = std::fs::metadata(dir).map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => "no server runs for the data folder".to_owned(),
        _ => format!("could not read the data folder {shown}: {e}"),
    })?;
    if !meta.is_dir() {
        return Err(format!("the data folder {shown} is not a directory"));
    }
    if writable_by_others(&meta) {
        return Err(format!(
            "other users can write the data folder {shown}; run chmod go-w on it"
        ));
    }
    let path = dir.join("server.json");
    let invalid = || "the server file is not valid".to_owned();
    let file_meta =
        std::fs::symlink_metadata(&path).map_err(|_| "no server runs for the data folder")?;
    if !file_meta.is_file() || file_meta.len() > MAX_SERVER_FILE_BYTES {
        return Err(invalid());
    }
    let mut text = String::new();
    let file = std::fs::File::open(&path).map_err(|_| invalid())?;
    // The file can grow between the stat and the read.
    file.take(MAX_SERVER_FILE_BYTES + 1)
        .read_to_string(&mut text)
        .map_err(|_| invalid())?;
    if text.len() as u64 > MAX_SERVER_FILE_BYTES {
        return Err(invalid());
    }
    parse_server(&text).ok_or_else(invalid)
}

fn parse_server(text: &str) -> Option<Server> {
    let value: serde_json::Value = serde_json::from_str(text).ok()?;
    let address = value.get("address")?.as_str()?.parse().ok()?;
    let port = u16::try_from(value.get("port")?.as_u64()?)
        .ok()
        .filter(|port| *port != 0)?;
    let token = value.get("token")?.as_str()?;
    Some(Server::local(address, port, token))
}

#[cfg(unix)]
fn writable_by_others(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o022 != 0
}

// No mode to check: refused, so no unchecked folder passes.
#[cfg(not(unix))]
fn writable_by_others(_meta: &std::fs::Metadata) -> bool {
    true
}

// ---------------------------------------------------------------------------
// Large pastes
// ---------------------------------------------------------------------------

/// A paste that went to a file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedPaste {
    pub path: String,
    pub bytes: usize,
    /// The text of the composer: `@<path> (N KiB pasted)`.
    pub reference: String,
}

/// The folder of the paste files: `~/.helyx/pastes`, or a folder of the
/// temporary directory when no home is set.
pub fn paste_dir(home: Option<OsString>) -> PathBuf {
    home.map_or_else(
        || std::env::temp_dir().join("helyx-pastes"),
        |home| PathBuf::from(home).join(".helyx/pastes"),
    )
}

/// Writes `text` to a new file of `dir`, mode 0600, in a folder of mode 0700.
/// The file is new, so a paste never writes over another file.
pub fn save_large_paste(text: &str, dir: &Path) -> std::io::Result<SavedPaste> {
    make_private_dir(dir)?;
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    for n in 0u32.. {
        let path = match n {
            0 => dir.join(format!("paste-{nanos}.txt")),
            n => dir.join(format!("paste-{nanos}-{n}.txt")),
        };
        match options.open(&path) {
            Ok(mut file) => {
                file.write_all(text.as_bytes())?;
                let bytes = text.len();
                return Ok(SavedPaste {
                    reference: format!("@{} ({} KiB pasted)", path.display(), bytes.div_ceil(1024)),
                    path: path.display().to_string(),
                    bytes,
                });
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
    unreachable!("the suffixes of a paste name never run out")
}

fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    let mut builder = DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(dir)?;
    // A folder that was there keeps its mode under `create`.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "helyx-code-test-{name}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        set_mode(&dir, 0o700);
        dir
    }

    fn set_mode(path: &Path, mode: u32) {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
        }
        let _ = (path, mode);
    }

    #[cfg(unix)]
    fn mode(path: &Path) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    fn provider(id: &str) -> Provider {
        Provider {
            id: id.into(),
            harness: false,
            available: true,
            models: vec![format!("{id}/m")],
            model_info: vec![],
        }
    }

    #[test]
    fn the_fake_provider_is_never_offered() {
        let shown = ProviderView::visible(&[provider("fake"), provider("anthropic")]);
        assert_eq!(shown.len(), 1);
        assert_eq!(shown[0].id, "anthropic");
        assert_eq!(shown[0].models, vec!["anthropic/m".to_owned()]);
    }

    #[test]
    fn a_provider_gives_the_webview_its_model_info_in_camel_case() {
        let mut claude = provider("claude-code");
        claude.model_info = vec![ModelInfo {
            id: "claude-code/m".into(),
            display_name: "M".into(),
            subscription: true,
            context_window: Some(200_000),
            effort_levels: vec!["low".into(), "high".into()],
            default_effort: Some("high".into()),
        }];
        let shown = serde_json::to_value(ProviderView::visible(&[claude])).unwrap();
        assert_eq!(
            shown[0]["modelInfo"],
            serde_json::json!([{
                "id": "claude-code/m",
                "displayName": "M",
                "billing": "subscription",
                "contextWindow": 200_000,
                "effortLevels": ["low", "high"],
                "defaultEffort": "high"
            }])
        );
    }

    #[test]
    fn the_data_dir_takes_the_argument_then_the_env_then_home() {
        let os = |s: &str| Some(OsString::from(s));
        assert_eq!(
            resolve_data_dir(os("/a"), os("/b"), os("/h")),
            Some(PathBuf::from("/a"))
        );
        assert_eq!(
            resolve_data_dir(os(""), os("/b"), os("/h")),
            Some(PathBuf::from("/b"))
        );
        assert_eq!(
            resolve_data_dir(None, None, os("/h")),
            Some(PathBuf::from("/h/.helyx/sessions"))
        );
        assert_eq!(resolve_data_dir(None, None, None), None);
    }

    #[test]
    fn the_initial_cwd_takes_the_env_then_the_current_dir_but_not_root() {
        let dir = tmp("cwd");
        let other = tmp("cwd-other");
        assert_eq!(
            initial_cwd(Some(dir.clone().into()), Some(other.clone())),
            Some(dir.clone())
        );
        let missing = dir.join("missing");
        assert_eq!(
            initial_cwd(Some(missing.into()), Some(other.clone())),
            Some(other.clone())
        );
        assert_eq!(
            initial_cwd(Some("".into()), Some(other.clone())),
            Some(other)
        );
        assert_eq!(initial_cwd(None, Some(PathBuf::from("/"))), None);
    }

    #[test]
    fn a_login_path_must_hold_an_absolute_folder() {
        assert_eq!(
            login_path(b"/opt/homebrew/bin:/usr/bin\n"),
            Some("/opt/homebrew/bin:/usr/bin".to_owned())
        );
        assert_eq!(login_path(b""), None);
        assert_eq!(login_path(b"motd\n/usr/bin"), None);
    }

    #[cfg(unix)]
    #[test]
    fn the_login_path_comes_from_the_shell() {
        let path = resolve_login_path(Path::new("/bin/sh")).expect("a PATH");
        assert!(path.contains('/'));
        assert_eq!(resolve_login_path(Path::new("/no/such/shell")), None);
    }

    #[test]
    fn a_server_file_gives_the_local_server() {
        let dir = tmp("server");
        std::fs::write(
            dir.join("server.json"),
            r#"{"address":"127.0.0.1","port":4000,"token":"t"}"#,
        )
        .unwrap();
        let server = read_local_server(&dir).expect("a server");
        let (address, port, token) = server.local_parts().expect("a local server");
        assert_eq!(
            (address.to_string(), port, token),
            ("127.0.0.1".into(), 4000, "t")
        );
    }

    #[test]
    fn a_bad_server_file_or_folder_is_refused() {
        let dir = tmp("bad-server");
        assert_eq!(
            read_local_server(&dir.join("missing")).unwrap_err(),
            "no server runs for the data folder"
        );
        assert_eq!(
            read_local_server(&dir).unwrap_err(),
            "no server runs for the data folder"
        );
        for text in [
            r#"{"address":"x","port":4000,"token":"t"}"#,
            r#"{"address":"127.0.0.1","port":0,"token":"t"}"#,
            r#"{"address":"127.0.0.1","port":70000,"token":"t"}"#,
            r#"{"address":"127.0.0.1","port":4000}"#,
            "not json",
        ] {
            std::fs::write(dir.join("server.json"), text).unwrap();
            assert_eq!(
                read_local_server(&dir).unwrap_err(),
                "the server file is not valid"
            );
        }
        std::fs::write(dir.join("server.json"), " ".repeat(5_000)).unwrap();
        assert_eq!(
            read_local_server(&dir).unwrap_err(),
            "the server file is not valid"
        );
        #[cfg(unix)]
        {
            set_mode(&dir, 0o777);
            assert!(read_local_server(&dir).unwrap_err().contains("chmod go-w"));
            set_mode(&dir, 0o700);
        }
    }

    #[test]
    fn a_large_paste_goes_to_a_private_file() {
        let dir = tmp("paste").join("pastes");
        let text = "x".repeat(40_000);
        let first = save_large_paste(&text, &dir).unwrap();
        let second = save_large_paste(&text, &dir).unwrap();
        assert_ne!(first.path, second.path);
        assert_eq!(first.bytes, 40_000);
        assert_eq!(first.reference, format!("@{} (40 KiB pasted)", first.path));
        assert_eq!(std::fs::read_to_string(&first.path).unwrap(), text);
        #[cfg(unix)]
        {
            assert_eq!(mode(&dir), 0o700);
            assert_eq!(mode(Path::new(&first.path)), 0o600);
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_paste_folder_that_was_open_becomes_private() {
        let dir = tmp("paste-open");
        set_mode(&dir, 0o755);
        save_large_paste("text", &dir).unwrap();
        assert_eq!(mode(&dir), 0o700);
    }

    #[test]
    fn the_paste_folder_is_under_home() {
        assert_eq!(
            paste_dir(Some("/h".into())),
            PathBuf::from("/h/.helyx/pastes")
        );
        assert!(paste_dir(None).ends_with("helyx-pastes"));
    }

    fn start(send: SendId, before: Option<&str>) -> StartFollowUp {
        StartFollowUp {
            send,
            before: before.map(str::to_owned),
            permission: Some(PermissionMode::Auto),
            interaction: Some(InteractionMode::Plan),
            prompt: Some("hello".into()),
        }
    }

    #[test]
    fn a_start_sends_its_modes_and_prompt_once_its_session_comes() {
        let mut bridge = Bridge::new("/d".into(), None);
        let send = bridge.send_id();
        bridge.wait_for_start(start(send, Some("old")));
        let mut shared = Shared::new();
        shared.followed = Some("old".into());
        shared.outcomes.push((send, SendOutcome::Pending));
        assert!(bridge.absorb(&mut shared).is_empty());

        shared.outcomes.push((send, SendOutcome::Ok));
        shared.followed = Some("new".into());
        let commands = bridge.absorb(&mut shared);
        assert_eq!(
            commands,
            vec![
                Command::Operation {
                    send: None,
                    operation: Operation::set_mode(
                        "new",
                        Some(PermissionMode::Auto),
                        Some(InteractionMode::Plan)
                    ),
                },
                Command::Operation {
                    send: None,
                    operation: Operation::prompt("new", "hello").unwrap(),
                },
            ]
        );
        assert!(bridge.absorb(&mut shared).is_empty());
    }

    #[test]
    fn a_failed_start_sends_nothing() {
        let mut bridge = Bridge::new("/d".into(), None);
        let send = bridge.send_id();
        bridge.wait_for_start(start(send, None));
        let mut shared = Shared::new();
        shared
            .outcomes
            .push((send, SendOutcome::Failed("x".into())));
        assert!(bridge.absorb(&mut shared).is_empty());
        shared.followed = Some("new".into());
        assert!(bridge.absorb(&mut shared).is_empty());
    }

    #[test]
    fn a_start_with_nothing_to_follow_up_sends_nothing() {
        let mut bridge = Bridge::new("/d".into(), None);
        let send = bridge.send_id();
        bridge.wait_for_start(StartFollowUp {
            send,
            before: None,
            permission: None,
            interaction: None,
            prompt: Some("  ".into()),
        });
        let mut shared = Shared::new();
        shared.outcomes.push((send, SendOutcome::Ok));
        shared.followed = Some("new".into());
        assert!(bridge.absorb(&mut shared).is_empty());
    }

    #[test]
    fn the_snapshot_keeps_drained_outcomes_and_numbers_replies() {
        let mut bridge = Bridge::new("/d".into(), Some("/p".into()));
        let mut shared = Shared::new();
        shared.outcomes.push((1, SendOutcome::Ok));
        shared.outcomes.push((2, SendOutcome::Failed("no".into())));
        shared.git.push(Reply::GitCommit("abc".into()));
        shared.replies.push(Reply::Aside("side".into()));
        shared.providers = vec![provider("fake"), provider("openai")];
        bridge.absorb(&mut shared);
        assert!(shared.outcomes.is_empty() && shared.git.is_empty() && shared.replies.is_empty());

        shared.replies.push(Reply::Transcript("words".into()));
        bridge.absorb(&mut shared);
        let snapshot = bridge.snapshot(&shared);
        assert_eq!(snapshot.initial_cwd.as_deref(), Some("/p"));
        assert_eq!(snapshot.providers.len(), 1);
        assert_eq!(
            snapshot.outcomes,
            vec![
                OutcomeView {
                    send: 1,
                    state: "ok",
                    reason: None
                },
                OutcomeView {
                    send: 2,
                    state: "failed",
                    reason: Some("no".into())
                },
            ]
        );
        let seqs: Vec<u64> = snapshot.replies.iter().map(|entry| entry.seq).collect();
        assert_eq!(seqs, vec![1, 2, 3]);

        let json = serde_json::to_value(&snapshot).unwrap();
        assert_eq!(json["replies"][0]["kind"], "git_commit");
        assert_eq!(json["replies"][0]["sha"], "abc");
        assert_eq!(json["replies"][1]["kind"], "aside");
        assert_eq!(json["dataDir"], "/d");
        assert_eq!(json["session"], serde_json::Value::Null);
    }

    #[test]
    fn the_bridge_keeps_bounded_outcomes_and_replies() {
        let mut bridge = Bridge::new("/d".into(), None);
        let mut shared = Shared::new();
        for send in 0..(MAX_OUTCOMES as u64 + 10) {
            shared.outcomes.push((send, SendOutcome::Ok));
            bridge.absorb(&mut shared);
        }
        for _ in 0..(MAX_REPLIES + 5) {
            shared.replies.push(Reply::Aside("a".into()));
            bridge.absorb(&mut shared);
        }
        let snapshot = bridge.snapshot(&shared);
        assert_eq!(snapshot.outcomes.len(), MAX_OUTCOMES);
        assert_eq!(snapshot.outcomes[0].send, 10);
        assert_eq!(snapshot.replies.len(), MAX_REPLIES);
        assert_eq!(snapshot.replies[0].seq, 6);
    }

    #[test]
    fn a_handoff_reply_serializes_in_camel_case() {
        let view = ReplyView::of(Reply::Handoff {
            prompt: "p".into(),
            source_session: "s".into(),
        })
        .unwrap();
        let json = serde_json::to_value(ReplyEntry {
            seq: 1,
            reply: view,
        })
        .unwrap();
        assert_eq!(
            json,
            serde_json::json!({"seq": 1, "kind": "handoff", "prompt": "p", "sourceSession": "s"})
        );
    }

    #[test]
    fn the_pair_replies_serialize_in_camel_case() {
        let entry = |reply| {
            serde_json::to_value(ReplyEntry {
                seq: 2,
                reply: ReplyView::of(reply).unwrap(),
            })
            .unwrap()
        };
        assert_eq!(
            entry(Reply::PairCreated {
                link: "helyx-pair:1:abc".into(),
                expires_ms: 600_000,
            }),
            serde_json::json!({"seq": 2, "kind": "pair_created", "link": "helyx-pair:1:abc", "expiresMs": 600_000})
        );
        assert_eq!(
            entry(Reply::PairList {
                peers: vec![PairedPeer {
                    kind: "client".into(),
                    name: "iphone".into(),
                    created_at: 7,
                    connected: true,
                }],
            }),
            serde_json::json!({"seq": 2, "kind": "pair_list", "peers": [
                {"kind": "client", "name": "iphone", "createdAt": 7, "connected": true}
            ]})
        );
        assert_eq!(
            entry(Reply::PairRevoked),
            serde_json::json!({"seq": 2, "kind": "pair_revoked"})
        );
    }
}
