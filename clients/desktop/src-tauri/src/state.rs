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
use helyx_client_core::link::{Link, name_ok};
use helyx_client_core::message::{Block, Message, Role};
use helyx_client_core::operation::Operation;
use helyx_client_core::records::{InboxState, ParentKind, Record, Status};
use helyx_client_net::send::{SendId, SendOutcome};
use helyx_client_net::{Command, FileStore, RequestLine, RequestState, Server, Shared, Store};
use serde::{Deserialize, Serialize};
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
    /// The server that the app connects to: the local one, or a paired one.
    pub active_server: ActiveServerView,
    /// The remote servers that this computer is paired with, by name.
    pub paired_servers: Vec<PairedServerView>,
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
    /// Older than the provider's current generation: behind "Show more".
    pub legacy: bool,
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
            legacy: info.legacy,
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
    pub op: String,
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
            op: line.op.clone(),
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
    #[serde(skip_serializing_if = "Option::is_none")]
    pub send: Option<SendId>,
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
    /// The result of a custom op (`invoke_op`): its op, and the result
    /// object of the server as it came.
    Custom {
        op: String,
        result: serde_json::Value,
    },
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
            Reply::Custom { op, result } => ReplyView::Custom {
                op,
                result: serde_json::to_value(&result).expect("a decoded Json is JSON"),
            },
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
    pub instance_id: Option<String>,
    pub permission_mode: Option<String>,
    pub interaction_mode: Option<String>,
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
            instance_id: state.instance_id.clone(),
            permission_mode: state.permission_mode.clone(),
            interaction_mode: state.interaction_mode.clone(),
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
    /// The local server, the paired servers, and which one is active.
    pub servers: Servers,
}

impl Bridge {
    pub fn new(data_dir: PathBuf, initial_cwd: Option<PathBuf>, servers: Servers) -> Bridge {
        Bridge {
            data_dir,
            initial_cwd,
            servers,
            revision: 0,
            next_send: 1,
            next_seq: 1,
            outcomes: BTreeMap::new(),
            replies: VecDeque::new(),
            start: None,
        }
    }

    /// The connection ended for a switch of the server: the outcomes and
    /// replies that it left are kept, and the start that waits is dropped.
    pub fn reset_connection(&mut self, shared: &mut Shared) {
        drop(self.absorb(shared));
        self.start = None;
        *shared = Shared::new();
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
        if shared.pairing_saved && self.servers.waits_for_save() {
            shared.pairing_saved = false;
            if let Err(err) = self.servers.finish_pairing() {
                eprintln!("helyx-code: could not save active server target: {err}");
            }
        }
        for (send, outcome) in shared.outcomes.drain(..) {
            self.outcomes.insert(send, OutcomeView::of(send, outcome));
        }
        while self.outcomes.len() > MAX_OUTCOMES {
            self.outcomes.pop_first();
        }
        let replies: Vec<_> = shared
            .git
            .drain(..)
            .chain(shared.replies.drain(..))
            .collect();
        for (send, raw) in replies {
            let Some(reply) = ReplyView::of(raw) else {
                continue;
            };
            self.replies.push_back(ReplyEntry {
                send,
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
    pub fn snapshot(&mut self, shared: &Shared) -> AppSnapshot {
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
            replies: self.replies.drain(..).collect(),
            session,
            active_server: self.servers.active(),
            paired_servers: self.servers.paired().to_vec(),
        }
    }
}

/// Session modes are part of start. Only the prompt follows it.
fn follow_up_commands(session: &str, start: StartFollowUp) -> Vec<Command> {
    let mut operations = vec![];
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
#[cfg(any(target_os = "macos", test))]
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

#[cfg(any(target_os = "macos", test))]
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
// The servers: the local one and the paired remote ones
// ---------------------------------------------------------------------------

/// The folder of the saved pairings, under the client folder.
const PAIRINGS: &str = "pairings";
/// The file of the server that the app connects to, under the client folder.
const TARGET_FILE: &str = "desktop_server.json";
/// The bytes of the target file.
const MAX_TARGET_BYTES: u64 = 1_024;
/// The URL of an app that carries a pairing link in its query, as
/// `clients/rust/ffi` reads it.
const PAIR_URL: &str = "helyx://pair?";

/// The server that the app connects to. The file of `Servers` saves it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum ServerTarget {
    /// The server of the data folder, on this computer.
    Local,
    /// A remote server, by the name of its saved pairing.
    Paired { name: String },
}

impl ServerTarget {
    /// The target that the webview names: `local`, or `paired` and a name.
    pub fn parse(kind: &str, name: Option<String>) -> Result<ServerTarget, String> {
        match (kind, name) {
            ("local", _) => Ok(ServerTarget::Local),
            ("paired", Some(name)) if name_ok(&name) => Ok(ServerTarget::Paired { name }),
            ("paired", _) => Err("a paired server needs a name of a-z, 0-9, and _".to_owned()),
            (other, _) => Err(format!("unknown server kind {other:?}")),
        }
    }
}

/// A remote server that this computer is paired with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PairedServerView {
    pub name: String,
    /// `host:port`, with an IPv6 host in brackets.
    pub address: String,
}

/// The server that the app connects to, for the webview.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum ActiveServerView {
    Local,
    Paired { name: String, address: String },
}

/// What a network thread connects to.
#[derive(Debug, Clone)]
pub enum Connect {
    /// The server of the data folder, whose file is read before each
    /// connection.
    Local(PathBuf),
    /// The paired server of a saved state, read before each connection.
    Paired { store: FileStore, name: String },
    /// A new pairing: its first connection carries the token of the link, and
    /// its state goes to `store` at the welcome.
    Pairing { store: FileStore, server: Server },
}

/// The server that the app connects to, and the paired servers that it can
/// switch to. The files live in the client folder: `desktop_server.json`,
/// and `pairings/<name>.json` (mode 0600 in a folder of mode 0700).
#[derive(Debug)]
pub struct Servers {
    dir: PathBuf,
    target: ServerTarget,
    /// The pairing whose state is not saved yet: its name and address.
    pairing: Option<PairedServerView>,
    paired: Vec<PairedServerView>,
}

impl Servers {
    /// The servers of the client folder `dir`, with the local one active and
    /// no file read.
    pub fn new(dir: PathBuf) -> Servers {
        Servers {
            dir,
            target: ServerTarget::Local,
            pairing: None,
            paired: vec![],
        }
    }

    /// The servers of the client folder `dir`, as its files save them. A
    /// target file that is missing or not valid is the local server.
    pub fn open(dir: PathBuf) -> Servers {
        let mut servers = Servers::new(dir);
        servers.target = read_target(&servers.dir);
        servers.refresh();
        if matches!(&servers.target, ServerTarget::Paired { name } if !servers.paired.iter().any(|s| &s.name == name))
        {
            servers.target = ServerTarget::Local;
        }
        servers
    }

    /// The store of the paired states.
    pub fn store(&self) -> FileStore {
        FileStore::new(self.dir.join(PAIRINGS))
    }

    #[cfg(test)]
    pub fn target(&self) -> &ServerTarget {
        &self.target
    }

    pub fn paired(&self) -> &[PairedServerView] {
        &self.paired
    }

    /// Whether a pairing waits for its state to be saved.
    pub fn waits_for_save(&self) -> bool {
        self.pairing.is_some()
    }

    /// Reads the paired servers again.
    pub fn refresh(&mut self) {
        self.paired = list_paired(&self.store(), &self.dir.join(PAIRINGS));
    }

    /// Completes a pending pairing once the network thread reports that the
    /// pairing state was saved on `welcome`, persisting the active target.
    pub fn finish_pairing(&mut self) -> Result<(), String> {
        self.pairing = None;
        self.refresh();
        write_target(&self.dir, &self.target)
    }

    /// The active server, with the address of its pairing.
    pub fn active(&self) -> ActiveServerView {
        match &self.target {
            ServerTarget::Local => ActiveServerView::Local,
            ServerTarget::Paired { name } => {
                let address = (self.paired.iter().chain(&self.pairing))
                    .find(|server| &server.name == name)
                    .map(|server| server.address.clone())
                    .unwrap_or_default();
                ActiveServerView::Paired {
                    name: name.clone(),
                    address,
                }
            }
        }
    }

    /// What a network thread of the active server connects to; `data_dir` is
    /// the folder of the local server.
    pub fn connect(&self, data_dir: &Path) -> Connect {
        match &self.target {
            ServerTarget::Local => Connect::Local(data_dir.to_path_buf()),
            ServerTarget::Paired { name } => Connect::Paired {
                store: self.store(),
                name: name.clone(),
            },
        }
    }

    /// Makes `target` the active server and saves it. A paired server must
    /// have a saved state. Gives whether the target changed.
    pub fn select(&mut self, target: ServerTarget) -> Result<bool, String> {
        if let ServerTarget::Paired { name } = &target {
            self.refresh();
            if !self.paired.iter().any(|server| &server.name == name) {
                return Err(format!("no paired server is named {name}"));
            }
        }
        if target == self.target && self.pairing.is_none() {
            return Ok(false);
        }
        write_target(&self.dir, &target)?;
        self.target = target;
        self.pairing = None;
        Ok(true)
    }

    /// Makes the server of `link` the active one in memory while its pairing
    /// runs; the target file is only written once `refresh` sees the saved state.
    pub fn begin_pairing(&mut self, link: &Link) -> Result<PairedServerView, String> {
        let view = PairedServerView {
            name: link.name.clone(),
            address: address(&link.host, link.port),
        };
        let target = ServerTarget::Paired {
            name: link.name.clone(),
        };
        self.target = target;
        self.pairing = Some(view.clone());
        Ok(view)
    }

    /// Deletes the saved pairing `name`. When it was active, the local server
    /// is active again. Gives whether it was active.
    pub fn remove(&mut self, name: &str) -> Result<bool, String> {
        if !name_ok(name) {
            return Err(format!("no paired server is named {name}"));
        }
        let pending = (self.pairing.as_ref()).is_some_and(|p| p.name == name);
        let path = self.store().path(name);
        match std::fs::remove_file(&path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && pending => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(format!("no paired server is named {name}"));
            }
            Err(e) => return Err(format!("could not remove {}: {e}", path.display())),
        }
        if pending {
            self.pairing = None;
        }
        self.refresh();
        let active = self.target
            == ServerTarget::Paired {
                name: name.to_owned(),
            };
        if active {
            self.target = ServerTarget::Local;
            write_target(&self.dir, &self.target)?;
        }
        Ok(active)
    }
}

/// The client folder of the desktop app: `~/.helyx`, else the data folder.
pub fn client_dir(home: Option<OsString>, data_dir: &Path) -> PathBuf {
    home.filter(|home| !home.is_empty()).map_or_else(
        || data_dir.to_path_buf(),
        |home| PathBuf::from(home).join(".helyx"),
    )
}

/// The paired server of the state `name` of `store`.
pub fn paired_server(store: &dyn Store, name: &str) -> Result<Server, String> {
    match store.load(name)? {
        Some(state) => Ok(Server::paired(state)),
        None => Err(format!(
            "the pairing {name} is not saved; pair this computer again"
        )),
    }
}

/// The link of `text`: the text of the link itself, or the `link` field of a
/// `helyx://pair?link=` URL, percent-decoded. The same rule as `parse_link`
/// of `clients/rust/ffi`.
pub fn parse_pair_link(text: &str) -> Result<Link, String> {
    let text = text.trim();
    let decoded;
    let text = match text.strip_prefix(PAIR_URL) {
        Some(query) => {
            let value = (query.split('&'))
                .find_map(|pair| pair.strip_prefix("link="))
                .ok_or("the URL has no link")?;
            decoded = percent_decode(value).ok_or("the link is not valid")?;
            decoded.as_str()
        }
        None => text,
    };
    Link::parse(text).map_err(|fault| fault.text().to_owned())
}

/// `text` with each `%XX` as its byte, or none when an escape or the UTF-8 is
/// not valid.
fn percent_decode(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.as_bytes();
    while let Some((&byte, tail)) = rest.split_first() {
        match byte {
            b'%' => {
                let hex = std::str::from_utf8(tail.get(..2)?).ok()?;
                bytes.push(u8::from_str_radix(hex, 16).ok()?);
                rest = &tail[2..];
            }
            _ => {
                bytes.push(byte);
                rest = tail;
            }
        }
    }
    String::from_utf8(bytes).ok()
}

/// `host:port`, with an IPv6 host in brackets.
fn address(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

/// The valid saved states of `folder`, by name. A file that does not load is
/// left out.
fn list_paired(store: &FileStore, folder: &Path) -> Vec<PairedServerView> {
    let Ok(entries) = std::fs::read_dir(folder) else {
        return vec![];
    };
    let mut paired: Vec<PairedServerView> = entries
        .filter_map(|entry| {
            let file = entry.ok()?.file_name();
            let name = file.to_str()?.strip_suffix(".json")?;
            let state = store.load(name).ok()??;
            Some(PairedServerView {
                name: state.name.clone(),
                address: address(&state.host, state.port),
            })
        })
        .collect();
    paired.sort_by(|a, b| a.name.cmp(&b.name));
    paired
}

/// The target of the file of `dir`, or the local server.
fn read_target(dir: &Path) -> ServerTarget {
    let path = dir.join(TARGET_FILE);
    let Ok(file) = std::fs::File::open(path) else {
        return ServerTarget::Local;
    };
    let mut text = String::new();
    if file
        .take(MAX_TARGET_BYTES)
        .read_to_string(&mut text)
        .is_err()
    {
        return ServerTarget::Local;
    }
    match serde_json::from_str(&text) {
        Ok(ServerTarget::Paired { name }) if name_ok(&name) => ServerTarget::Paired { name },
        _ => ServerTarget::Local,
    }
}

/// Saves `target` in the file of `dir`, mode 0600, by a rename.
fn write_target(dir: &Path, target: &ServerTarget) -> Result<(), String> {
    let path = dir.join(TARGET_FILE);
    let fail = |e: std::io::Error| format!("could not save {}: {e}", path.display());
    std::fs::create_dir_all(dir).map_err(fail)?;
    let temp = dir.join(format!(".{TARGET_FILE}.{}.tmp", std::process::id()));
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let bytes = serde_json::to_vec(target).expect("a target serializes");
    let written = options
        .open(&temp)
        .and_then(|mut file| file.write_all(&bytes))
        .and_then(|()| std::fs::rename(&temp, &path));
    if written.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    written.map_err(fail)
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
            legacy: true,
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
                "defaultEffort": "high",
                "legacy": true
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
            prompt: Some("hello".into()),
        }
    }

    #[test]
    fn a_start_sends_only_its_prompt_once_its_session_comes() {
        let mut bridge = Bridge::new("/d".into(), None, Servers::new("/c".into()));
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
            vec![Command::Operation {
                send: None,
                operation: Operation::prompt("new", "hello").unwrap(),
            },]
        );
        assert!(bridge.absorb(&mut shared).is_empty());
    }

    #[test]
    fn a_failed_start_sends_nothing() {
        let mut bridge = Bridge::new("/d".into(), None, Servers::new("/c".into()));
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
        let mut bridge = Bridge::new("/d".into(), None, Servers::new("/c".into()));
        let send = bridge.send_id();
        bridge.wait_for_start(StartFollowUp {
            send,
            before: None,
            prompt: Some("  ".into()),
        });
        let mut shared = Shared::new();
        shared.outcomes.push((send, SendOutcome::Ok));
        shared.followed = Some("new".into());
        assert!(bridge.absorb(&mut shared).is_empty());
    }

    #[test]
    fn the_snapshot_keeps_drained_outcomes_and_numbers_replies() {
        let mut bridge = Bridge::new("/d".into(), Some("/p".into()), Servers::new("/c".into()));
        let mut shared = Shared::new();
        shared.outcomes.push((1, SendOutcome::Ok));
        shared.outcomes.push((2, SendOutcome::Failed("no".into())));
        shared.git.push((Some(1), Reply::GitCommit("abc".into())));
        shared.replies.push((Some(1), Reply::Aside("side".into())));
        shared.providers = vec![provider("fake"), provider("openai")];
        bridge.absorb(&mut shared);
        assert!(shared.outcomes.is_empty() && shared.git.is_empty() && shared.replies.is_empty());

        shared
            .replies
            .push((Some(1), Reply::Transcript("words".into())));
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
        let mut bridge = Bridge::new("/d".into(), None, Servers::new("/c".into()));
        let mut shared = Shared::new();
        for send in 0..(MAX_OUTCOMES as u64 + 10) {
            shared.outcomes.push((send, SendOutcome::Ok));
            bridge.absorb(&mut shared);
        }
        for _ in 0..(MAX_REPLIES + 5) {
            shared.replies.push((Some(1), Reply::Aside("a".into())));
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
            send: None,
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
    fn a_custom_reply_carries_its_send_and_its_result_as_it_came() {
        let result = helyx_client_core::json::decode(r#"{"item_id":4,"tags":["a"]}"#).unwrap();
        let view = ReplyView::of(Reply::Custom {
            op: "todo.add".into(),
            result,
        })
        .unwrap();
        let json = serde_json::to_value(ReplyEntry {
            send: Some(7),
            seq: 1,
            reply: view,
        })
        .unwrap();
        // The keys of the result are those of the extension: none is renamed.
        assert_eq!(
            json,
            serde_json::json!({"send": 7, "seq": 1, "kind": "custom", "op": "todo.add",
                "result": {"item_id": 4, "tags": ["a"]}})
        );
    }

    #[test]
    fn the_pair_replies_serialize_in_camel_case() {
        let entry = |reply| {
            serde_json::to_value(ReplyEntry {
                send: None,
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

    const LINK: &str = "helyx-pair:1:eyJhIjoiMTAwLjY0LjAuMjo0NDQzIiwidCI6InRvayIsInAiOiJBQUVDQXdRRkJnY0lDUW9MREEwT0R4QVJFaE1VRlJZWEdCa2FHeHdkSGg4IiwiayI6ImNsaWVudCIsIm4iOiJtYWNib29rIn0";
    const PIN: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

    fn save_pairing(servers: &Servers, name: &str, host: &str) {
        let state = helyx_client_net::State {
            host: host.into(),
            port: 4443,
            pin: PIN.into(),
            name: name.into(),
            key: helyx_client_core::key::Key::generate(),
            bundle_key: None,
        };
        servers.store().save(&state, true).unwrap();
    }

    #[test]
    fn a_pair_link_comes_raw_or_in_a_url() {
        let raw = parse_pair_link(&format!("  {LINK}\n")).unwrap();
        assert_eq!(
            (raw.host.as_str(), raw.port, raw.name.as_str()),
            ("100.64.0.2", 4443, "macbook")
        );
        let encoded = LINK.replace(':', "%3A");
        let url = parse_pair_link(&format!("helyx://pair?v=1&link={encoded}")).unwrap();
        assert_eq!(url, raw);
        assert_eq!(
            parse_pair_link("helyx://pair?x=1").unwrap_err(),
            "the URL has no link"
        );
        assert_eq!(
            parse_pair_link("helyx://pair?link=%zz").unwrap_err(),
            "the link is not valid"
        );
        assert_eq!(
            parse_pair_link("helyx-pair:2:abc").unwrap_err(),
            "the link does not start with helyx-pair:1:"
        );
    }

    #[test]
    fn a_server_target_comes_from_the_webview() {
        assert_eq!(ServerTarget::parse("local", None), Ok(ServerTarget::Local));
        assert_eq!(
            ServerTarget::parse("paired", Some("vps".into())),
            Ok(ServerTarget::Paired { name: "vps".into() })
        );
        assert!(ServerTarget::parse("paired", None).is_err());
        assert!(ServerTarget::parse("paired", Some("../x".into())).is_err());
        assert!(ServerTarget::parse("cloud", None).is_err());
    }

    #[test]
    fn the_client_dir_is_under_home_else_the_data_dir() {
        assert_eq!(
            client_dir(Some("/h".into()), Path::new("/d")),
            PathBuf::from("/h/.helyx")
        );
        assert_eq!(client_dir(None, Path::new("/d")), PathBuf::from("/d"));
    }

    #[test]
    fn servers_switch_between_local_and_a_saved_pairing() {
        let dir = tmp("servers");
        let mut servers = Servers::open(dir.clone());
        assert_eq!(servers.target(), &ServerTarget::Local);
        assert!(servers.paired().is_empty());
        let vps = ServerTarget::Paired { name: "vps".into() };
        assert_eq!(
            servers.select(vps.clone()).unwrap_err(),
            "no paired server is named vps"
        );

        save_pairing(&servers, "vps", "fd7a::1");
        save_pairing(&servers, "box", "box.tail.net");
        assert_eq!(servers.select(vps.clone()), Ok(true));
        assert_eq!(servers.select(vps.clone()), Ok(false));
        assert_eq!(
            servers.active(),
            ActiveServerView::Paired {
                name: "vps".into(),
                address: "[fd7a::1]:4443".into()
            }
        );
        let names: Vec<&str> = servers.paired().iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, ["box", "vps"]);
        #[cfg(unix)]
        {
            assert_eq!(mode(&dir.join("pairings")), 0o700);
            assert_eq!(mode(&dir.join("pairings/vps.json")), 0o600);
            assert_eq!(mode(&dir.join(TARGET_FILE)), 0o600);
        }
        assert!(
            matches!(servers.connect(Path::new("/d")), Connect::Paired { name, .. } if name == "vps")
        );

        let reopened = Servers::open(dir.clone());
        assert_eq!(reopened.target(), &vps);
        assert_eq!(reopened.paired().len(), 2);

        assert_eq!(servers.remove("box"), Ok(false));
        assert_eq!(servers.target(), &vps);
        assert_eq!(servers.remove("vps"), Ok(true));
        assert_eq!(servers.target(), &ServerTarget::Local);
        assert!(servers.paired().is_empty());
        assert!(servers.remove("vps").is_err());
        assert_eq!(Servers::open(dir.clone()).target(), &ServerTarget::Local);
        assert!(
            matches!(servers.connect(Path::new("/d")), Connect::Local(path) if path == Path::new("/d"))
        );
    }

    #[test]
    fn a_pairing_is_active_before_its_state_is_saved() {
        let dir = tmp("pairing");
        let mut servers = Servers::open(dir.clone());
        let link = parse_pair_link(LINK).unwrap();
        let view = servers.begin_pairing(&link).unwrap();
        assert_eq!(
            view,
            PairedServerView {
                name: "macbook".into(),
                address: "100.64.0.2:4443".into()
            }
        );
        assert!(servers.waits_for_save());
        assert_eq!(
            servers.active(),
            ActiveServerView::Paired {
                name: "macbook".into(),
                address: "100.64.0.2:4443".into()
            }
        );
        assert!(servers.paired().is_empty());
        // Before the pairing succeeds, the saved target stays local on disk.
        assert_eq!(Servers::open(dir.clone()).target(), &ServerTarget::Local);
        save_pairing(&servers, "macbook", "100.64.0.2");
        // Merely refreshing does not mark a re-pairing complete before welcome.
        servers.refresh();
        assert!(servers.waits_for_save());
        assert_eq!(Servers::open(dir.clone()).target(), &ServerTarget::Local);
        servers.finish_pairing().unwrap();
        assert!(!servers.waits_for_save());
        assert_eq!(servers.paired().len(), 1);
        assert_eq!(
            Servers::open(dir.clone()).target(),
            &ServerTarget::Paired {
                name: "macbook".into()
            }
        );
        // A pairing that never saved its state can be removed.
        let mut other = Servers::open(tmp("pairing-removed"));
        other.begin_pairing(&link).unwrap();
        assert_eq!(other.remove("macbook"), Ok(true));
        assert_eq!(other.target(), &ServerTarget::Local);
    }

    #[test]
    fn a_bad_target_file_is_the_local_server() {
        let dir = tmp("bad-target");
        for text in [
            "not json",
            r#"{"kind":"paired"}"#,
            r#"{"kind":"paired","name":"../x"}"#,
            r#"{"kind":"cloud"}"#,
        ] {
            std::fs::write(dir.join(TARGET_FILE), text).unwrap();
            assert_eq!(Servers::open(dir.clone()).target(), &ServerTarget::Local);
        }
    }

    #[test]
    fn a_missing_pairing_is_the_line_of_the_connection() {
        let servers = Servers::new(tmp("missing"));
        assert_eq!(
            paired_server(&servers.store(), "vps").unwrap_err(),
            "the pairing vps is not saved; pair this computer again"
        );
    }

    #[test]
    fn the_snapshot_names_the_active_server() {
        let mut bridge = Bridge::new("/d".into(), None, Servers::new("/c".into()));
        let json = serde_json::to_value(bridge.snapshot(&Shared::new())).unwrap();
        assert_eq!(json["activeServer"], serde_json::json!({"kind": "local"}));
        assert_eq!(json["pairedServers"], serde_json::json!([]));
        let view = ActiveServerView::Paired {
            name: "vps".into(),
            address: "h:1".into(),
        };
        assert_eq!(
            serde_json::to_value(view).unwrap(),
            serde_json::json!({"kind": "paired", "name": "vps", "address": "h:1"})
        );
    }
}
