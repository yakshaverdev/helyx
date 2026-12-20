//! The object that the bindings expose: the network thread of one server, the
//! operations that the desktop app sends, and the callback that the host
//! implements (`docs/features/client-kit.md`, "Bindings for Swift" and "A
//! remote server").

use crate::blocks;
use crate::convert;
use crate::types::{
    AskAnswer, DiffScope, InteractionMode, NetError, NewWorktree, OrganizeAction, PermissionMode,
    Route, Snapshot, Transcribe,
};
use helyx_client_core::link::Link;
use helyx_client_core::operation::{self, Invalid, Operation};
use helyx_client_net::{self, Command, Server, Shared, State, Store};
use std::net::IpAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel, sync_channel};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Minimum interval between consecutive streaming snapshot callbacks (~30 Hz).
const SNAPSHOT_COALESCE: Duration = Duration::from_millis(32);

/// What the host receives on each change of the network layer: the same state
/// that the desktop window reads, as one owned snapshot.
#[uniffi::export(rust, foreign)]
pub trait NetListener: Send + Sync {
    /// A change of the connection, of a request, or of the followed session.
    /// A listener that fails does not stop the network layer: the next change
    /// calls it again.
    fn on_snapshot(&self, snapshot: Snapshot) -> Result<(), NetError>;
}

/// Where a host saves the state of a pairing: its keychain, or a file. The
/// network layer calls it at the `welcome` of a pairing, before any other
/// frame of the connection.
#[uniffi::export(rust, foreign)]
pub trait PairingStorage: Send + Sync {
    /// Saves the state of a pairing: the address, the pin, the name, and the
    /// key, as the JSON text of `State`.
    fn save(&self, state: Vec<u8>) -> Result<(), NetError>;
    /// The state saved for `name`, or none when there is none.
    fn load(&self, name: String) -> Result<Option<Vec<u8>>, NetError>;
}

/// The network layer of one server: it starts the thread at `new` and stops it
/// at drop, which waits for the thread and thus for a connect or an upgrade
/// that it waits on (at most their waits), unless the drop runs on that thread
/// itself. Each method states one intent of the host; the callback reports
/// what became of it. A method that refuses its input throws `NetError`,
/// because nothing went on the wire.
#[derive(uniffi::Object)]
pub struct Connection {
    /// The channel of the network thread; none after the drop takes it.
    commands: Mutex<Option<Sender<Command>>>,
    thread: Mutex<Option<JoinHandle<()>>>,
    emitter: Mutex<Option<JoinHandle<()>>>,
    /// The number of the next send: 1 at the start of the connection, and one
    /// more for each operation that a method sends, as the window numbers its
    /// sends (`helyx_client_net::send::SendId`).
    next_send: AtomicU64,
}

#[uniffi::export]
impl Connection {
    /// Starts the network thread of the local server at `address`:`port`, with
    /// the token of its handshake. The thread connects at once, and the
    /// callback reports the first state.
    #[uniffi::constructor]
    pub fn new(
        address: String,
        port: u16,
        token: String,
        listener: Arc<dyn NetListener>,
    ) -> Result<Arc<Connection>, NetError> {
        let address: IpAddr = address.parse().map_err(|_| NetError::Invalid {
            reason: "the address is not an IP address".to_owned(),
        })?;
        Ok(start(Server::local(address, port, token), None, listener))
    }

    /// As `new`, with `fallbacks` to try in order after `address` when a
    /// connection fails to open.
    #[uniffi::constructor]
    pub fn new_with_fallbacks(
        address: String,
        port: u16,
        token: String,
        fallbacks: Vec<Route>,
        listener: Arc<dyn NetListener>,
    ) -> Result<Arc<Connection>, NetError> {
        let address: IpAddr = address.parse().map_err(|_| NetError::Invalid {
            reason: "the address is not an IP address".to_owned(),
        })?;
        let server = Server::local(address, port, token).with_fallbacks(routes(fallbacks)?);
        Ok(start(server, None, listener))
    }

    /// Pairs with the server of `link`, saves the state through `storage` at
    /// the `welcome`, and goes on with the same connection as a paired client.
    /// `link` is the text of the link or a `helyx://pair?link=` URL that
    /// carries it (`parse_link`). A link that does not parse throws
    /// `NetError`, and nothing goes on the wire.
    #[uniffi::constructor]
    pub fn pair(
        link: String,
        storage: Arc<dyn PairingStorage>,
        listener: Arc<dyn NetListener>,
    ) -> Result<Arc<Connection>, NetError> {
        let link = parse_link(&link)?;
        let store = Arc::new(CallbackStore(storage));
        let server =
            Server::pair(&link, store.as_ref()).map_err(|reason| NetError::Invalid { reason })?;
        Ok(start(server, Some(store), listener))
    }

    /// Starts the network thread of a paired server from the state that the
    /// host saved, as the bytes of `State`. A state that is not valid throws
    /// `NetError`.
    #[uniffi::constructor]
    pub fn paired(
        state: Vec<u8>,
        listener: Arc<dyn NetListener>,
    ) -> Result<Arc<Connection>, NetError> {
        let state = parse_state(state).map_err(|reason| NetError::Invalid { reason })?;
        Ok(start(Server::paired(state), None, listener))
    }

    /// As `paired`, with `fallbacks` to try in order after the address of the
    /// state when a connection fails to open, such as the Tailscale address
    /// of the server after its LAN one. The pin and the key stay those of the
    /// state: a route is only another way to reach the same server.
    #[uniffi::constructor]
    pub fn paired_with_fallbacks(
        state: Vec<u8>,
        fallbacks: Vec<Route>,
        listener: Arc<dyn NetListener>,
    ) -> Result<Arc<Connection>, NetError> {
        let state = parse_state(state).map_err(|reason| NetError::Invalid { reason })?;
        let server = Server::paired(state).with_fallbacks(routes(fallbacks)?);
        Ok(start(server, None, listener))
    }

    /// As `paired_with_fallbacks`, with `storage` so pinned keys (such as the
    /// server's mobile bundle Ed25519 key) persist across restarts.
    #[uniffi::constructor]
    pub fn paired_with_storage(
        state: Vec<u8>,
        fallbacks: Vec<Route>,
        storage: Arc<dyn PairingStorage>,
        listener: Arc<dyn NetListener>,
    ) -> Result<Arc<Connection>, NetError> {
        let state = parse_state(state).map_err(|reason| NetError::Invalid { reason })?;
        let store = Arc::new(CallbackStore(storage));
        let server = Server::paired(state).with_fallbacks(routes(fallbacks)?);
        Ok(start(server, Some(store), listener))
    }

    /// Follows `session`, and stops following the one before.
    pub fn follow(&self, session: String) -> Result<(), NetError> {
        self.send(Command::Follow(session))
    }

    /// Asks the live sessions of the server now.
    pub fn live_sessions(&self) -> Result<(), NetError> {
        self.send(Command::Live)
    }

    /// Asks a page of the saved sessions; `after` is the `next` of the page
    /// before, or none for the first page.
    pub fn saved_sessions(&self, after: Option<String>) -> Result<(), NetError> {
        self.send(Command::Saved { after })
    }

    /// Starts a session in `cwd`, and follows the one that the server makes.
    /// Gives the number of the send, whose outcome comes in the snapshot.
    pub fn start_session(&self, cwd: String) -> Result<u64, NetError> {
        self.perform(Operation::start(&cwd, None))
    }

    /// Resumes the session `id`, and follows it. Gives the number of the send,
    /// whose outcome comes in the snapshot.
    pub fn resume_session(&self, id: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::resume(&id)))
    }

    /// Sends `text` as the prompt of a turn of `session`. Gives the number of
    /// the send, whose outcome comes in the snapshot.
    pub fn prompt(&self, session: String, text: String) -> Result<u64, NetError> {
        self.perform(Operation::prompt(&session, &text))
    }

    /// Sends `text` to the running turn of `session`. Gives the number of the
    /// send, whose outcome comes in the snapshot.
    pub fn steer(&self, session: String, text: String) -> Result<u64, NetError> {
        self.perform(Operation::steer(&session, &text))
    }

    /// Sends `text` to the session after its running turn. Gives the number of
    /// the send, whose outcome comes in the snapshot.
    pub fn follow_up(&self, session: String, text: String) -> Result<u64, NetError> {
        self.perform(Operation::follow_up(&session, &text))
    }

    /// Aborts the running turn of `session`. Gives the number of the send,
    /// whose outcome comes in the snapshot.
    pub fn abort(&self, session: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::abort(&session)))
    }

    /// Stops `session`: a running turn aborts first, and the session ends.
    /// Gives the number of the send, whose outcome comes in the snapshot.
    pub fn stop(&self, session: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::stop(&session)))
    }

    /// Switches `session` to `model` for its next turn. The core checks the
    /// ref before it goes. Gives the number of the send, whose outcome comes
    /// in the snapshot.
    pub fn set_model(&self, session: String, model: String) -> Result<u64, NetError> {
        self.perform(Operation::set_model(&session, &model))
    }

    /// Compacts `session` with `text` as the instructions, or with none when
    /// the text is empty. Gives the number of the send, whose outcome comes
    /// in the snapshot.
    pub fn compact(&self, session: String, text: String) -> Result<u64, NetError> {
        self.perform(Operation::compact(&session, &text))
    }

    /// Answers the ask `ask_id` of `session`. Gives the number of the send,
    /// whose outcome comes in the snapshot.
    pub fn answer(
        &self,
        session: String,
        ask_id: String,
        answer: AskAnswer,
    ) -> Result<u64, NetError> {
        self.perform(Operation::answer(
            &session,
            &ask_id,
            blocks::answer_json(answer),
        ))
    }

    /// Starts a session in `cwd` with `model` (the default of the server when
    /// none), in a new git worktree of `cwd` when `worktree` is some, and
    /// follows the session that the server makes.
    pub fn start_session_with(
        &self,
        cwd: String,
        model: Option<String>,
        worktree: Option<NewWorktree>,
        permission: PermissionMode,
        effort: Option<String>,
    ) -> Result<u64, NetError> {
        let tree = worktree.map(|w| operation::NewWorktree {
            branch: w.branch,
            base: w.base,
            start_from_origin: w.start_from_origin,
        });
        self.perform(Operation::start_with(
            &cwd,
            model.as_deref(),
            tree,
            Some(permission_mode(permission)),
            None,
            effort.as_deref(),
        ))
    }

    /// Resumes the newest session of `cwd`, and follows it. Gives the number
    /// of the send, whose outcome comes in the snapshot.
    pub fn resume_folder(&self, cwd: String) -> Result<u64, NetError> {
        self.perform(Operation::resume_folder(&cwd))
    }

    /// Switches `session` to `model` with the reasoning `effort`, one of the
    /// `effort_levels` of the model, or the default of the provider when
    /// none. Gives the number of the send, whose outcome comes in the
    /// snapshot.
    pub fn set_model_with_effort(
        &self,
        session: String,
        model: String,
        effort: Option<String>,
    ) -> Result<u64, NetError> {
        self.perform(Operation::set_model_with_effort(
            &session,
            &model,
            effort.as_deref(),
        ))
    }

    /// Sets the modes of the harness of `session`; a none keeps that mode.
    /// Gives the number of the send, whose outcome comes in the snapshot.
    pub fn set_mode(
        &self,
        session: String,
        permission: Option<PermissionMode>,
        interaction: Option<InteractionMode>,
    ) -> Result<u64, NetError> {
        self.perform(Ok(Operation::set_mode(
            &session,
            permission.map(permission_mode),
            interaction.map(interaction_mode),
        )))
    }

    /// Triages the record of `session` in the inbox of a Hub. The changed
    /// record comes on the records feed. Gives the number of the send, whose
    /// outcome comes in the snapshot.
    pub fn organize_session(
        &self,
        session: String,
        action: OrganizeAction,
    ) -> Result<u64, NetError> {
        self.perform(Ok(Operation::session_organize(&session, organize(action))))
    }

    /// Asks the provider plugins of the server again; the reply replaces
    /// `Snapshot::providers`. Each welcome asks them already. Gives the
    /// number of the send, whose outcome comes in the snapshot.
    pub fn list_providers(&self) -> Result<u64, NetError> {
        self.perform(Ok(Operation::providers_list()))
    }

    /// Asks the worktrees of the repository of `cwd`, with no request line,
    /// for the badges of a host's rows; the reply fills
    /// `Snapshot::worktrees`, and a refusal sends nothing.
    pub fn list_worktrees(&self, cwd: String) -> Result<(), NetError> {
        self.send(Command::Worktrees(cwd))
    }

    /// Removes the worktree at `path` that the server made; the server
    /// refuses one with changes unless `force`. Gives the number of the send,
    /// whose outcome comes in the snapshot.
    pub fn remove_worktree(&self, path: String, force: bool) -> Result<u64, NetError> {
        self.perform(Operation::worktrees_remove(&path, force))
    }

    /// Asks the diff of the repository of `cwd`; a `base` needs
    /// `DiffScope::Branch`. The reply comes once as `WireReply::GitDiff`.
    /// Gives the number of the send, whose outcome comes in the snapshot.
    pub fn git_diff(
        &self,
        cwd: String,
        scope: DiffScope,
        base: Option<String>,
    ) -> Result<u64, NetError> {
        let scope = match scope {
            DiffScope::Uncommitted => operation::DiffScope::Uncommitted,
            DiffScope::Branch => operation::DiffScope::Branch,
        };
        self.perform(Operation::git_diff(&cwd, scope, base.as_deref()))
    }

    /// Commits every change of `cwd` with `message`, or `paths` only. The
    /// reply comes once as `WireReply::GitCommit`. Gives the number of the
    /// send, whose outcome comes in the snapshot.
    pub fn git_commit(
        &self,
        cwd: String,
        message: String,
        paths: Option<Vec<String>>,
    ) -> Result<u64, NetError> {
        self.perform(Operation::git_commit(&cwd, &message, paths))
    }

    /// Pushes the current branch of `cwd`. The reply comes once as
    /// `WireReply::GitPush`. Gives the number of the send, whose outcome
    /// comes in the snapshot.
    pub fn git_push(&self, cwd: String) -> Result<u64, NetError> {
        self.perform(Operation::git_push(&cwd))
    }

    /// Searches the text of the saved sessions: every word of `query` must
    /// appear. `cwd` keeps one folder; `limit` is 1 to 100, default 20. The
    /// reply comes once as `WireReply::SessionsSearch`. Gives the number of
    /// the send, whose outcome comes in the snapshot.
    pub fn search_sessions(
        &self,
        query: String,
        cwd: Option<String>,
        limit: Option<u32>,
    ) -> Result<u64, NetError> {
        self.perform(Operation::sessions_search(
            &query,
            cwd.as_deref(),
            limit.map(u64::from),
        ))
    }

    /// Asks a side question about `session`, answered by one call of `model`
    /// (the model of the session when none); the session does not change.
    /// The reply comes once as `WireReply::Aside`. Gives the number of the
    /// send, whose outcome comes in the snapshot.
    pub fn aside(
        &self,
        session: String,
        text: String,
        model: Option<String>,
    ) -> Result<u64, NetError> {
        self.perform(Operation::session_aside(&session, &text, model.as_deref()))
    }

    /// Drafts the first prompt of a fresh session that goes on from
    /// `session`, focused on `goal` when it has one. The reply comes once as
    /// `WireReply::Handoff`. Gives the number of the send, whose outcome
    /// comes in the snapshot.
    pub fn handoff(
        &self,
        session: String,
        goal: Option<String>,
        model: Option<String>,
    ) -> Result<u64, NetError> {
        self.perform(Operation::session_handoff(
            &session,
            goal.as_deref(),
            model.as_deref(),
        ))
    }

    /// Asks the turn checkpoints of `session`, newest first. The reply comes
    /// once as `WireReply::CheckpointsList`. Gives the number of the send,
    /// whose outcome comes in the snapshot.
    pub fn checkpoints_list(&self, session: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::checkpoints_list(&session)))
    }

    /// Asks the diff of `session` from the checkpoint `from` to `to`, or to
    /// the work tree with no `to`. Each is a turn id or the full ref of a
    /// checkpoint of the session. The reply comes once as
    /// `WireReply::CheckpointsDiff`. Gives the number of the send, whose
    /// outcome comes in the snapshot.
    pub fn checkpoints_diff(
        &self,
        session: String,
        from: String,
        to: Option<String>,
    ) -> Result<u64, NetError> {
        self.perform(Operation::checkpoints_diff(&session, &from, to.as_deref()))
    }

    /// Restores the work tree of `session` to the checkpoint of `turn_id`.
    /// The reply comes once as `WireReply::CheckpointsRestore`. Gives the
    /// number of the send, whose outcome comes in the snapshot.
    pub fn checkpoints_restore(&self, session: String, turn_id: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::checkpoints_restore(&session, &turn_id)))
    }

    pub fn push_register(
        &self,
        device: String,
        token: String,
        platform: String,
    ) -> Result<u64, NetError> {
        self.perform(Ok(Operation::push_register(device, token, platform)))
    }

    pub fn push_unregister(&self, device: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::push_unregister(device)))
    }

    pub fn mobile_manifest(&self, platform: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::mobile_manifest(platform)))
    }

    pub fn mobile_health(&self, version: String, status: String) -> Result<u64, NetError> {
        self.perform(Ok(Operation::mobile_health(version, status)))
    }

    /// Transcribes `audio_base64`, the base64 (RFC 4648, with padding) of
    /// the audio bytes, with the transcriber of the server. The reply comes
    /// once as `WireReply::Transcript`. Gives the number of the send, whose
    /// outcome comes in the snapshot.
    pub fn voice_transcribe(
        &self,
        audio_base64: String,
        options: Transcribe,
    ) -> Result<u64, NetError> {
        self.perform(Operation::voice_transcribe(
            &audio_base64,
            operation::Transcribe {
                mime: options.mime,
                language: options.language,
                draft: options.draft,
                cleanup_model: options.cleanup_model,
            },
        ))
    }

    /// Sends the op `op` with `params_json`, the JSON text of an object, as
    /// it is: an op that this library has no method for, such as the op of a
    /// product extension. The reply comes once as `WireReply::Custom` with
    /// the number of this send and the result object as JSON text; an error
    /// comes as the outcome of the send, `<code>: <text>` with the code of
    /// the extension. An op name or params that are not valid throw
    /// `NetError`, and nothing goes on the wire.
    pub fn invoke_op(&self, op: String, params_json: String) -> Result<u64, NetError> {
        self.perform(Operation::custom_json(&op, &params_json))
    }

    /// Tells the network layer that the app is active again: a socket that a
    /// suspend left dead is dropped, and the connection starts again on the
    /// path of a lost connection.
    pub fn became_active(&self) -> Result<(), NetError> {
        self.send(Command::BecameActive)
    }
}

impl Connection {
    fn send(&self, command: Command) -> Result<(), NetError> {
        let commands = self.commands.lock().unwrap_or_else(PoisonError::into_inner);
        match commands.as_ref() {
            Some(sender) => sender.send(command).map_err(|_| NetError::Stopped),
            None => Err(NetError::Stopped),
        }
    }

    fn perform(&self, operation: Result<Operation, Invalid>) -> Result<u64, NetError> {
        let operation = operation.map_err(|invalid| NetError::Invalid {
            reason: invalid.text().to_owned(),
        })?;
        let send = self.next_send.fetch_add(1, Ordering::SeqCst);
        self.send(Command::Operation {
            send: Some(send),
            operation,
        })?;
        Ok(send)
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        // The wake-up ends the connection as a lost connection does, and the
        // closed channel ends the loop at its next wait, so the thread opens no
        // new connection: the socket of the host closes within the poll of a
        // read, the pause of a reconnect, or the wait of a connect or an
        // upgrade.
        let sender = self
            .commands
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(sender) = sender {
            helyx_client_net::stop(&sender);
        }
        let thread = self
            .thread
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(thread) = thread {
            // A host that releases the last handle of the connection in
            // `on_snapshot` drops it on the emitter thread; never join self.
            if thread.thread().id() != std::thread::current().id() {
                let _ = thread.join();
            }
        }
        let emitter = self
            .emitter
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(emitter) = emitter
            && emitter.thread().id() != std::thread::current().id()
        {
            let _ = emitter.join();
        }
    }
}

/// The name that a pairing link gives this client, which is also the name
/// that `PairingStorage::load` takes for its saved state. `link` is the text of
/// the link or a `helyx://pair?link=` URL that carries it. A link that does
/// not parse throws `NetError`.
#[uniffi::export]
pub fn pairing_name(link: String) -> Result<String, NetError> {
    parse_link(&link).map(|link| link.name)
}

/// The URL of an app that carries a pairing link in its query.
const PAIR_URL: &str = "helyx://pair?";

/// The link of `text`: the text of the link itself, or the `link` field of
/// a `helyx://pair?link=` URL, percent-decoded.
fn parse_link(text: &str) -> Result<Link, NetError> {
    let invalid = |reason: &str| NetError::Invalid {
        reason: reason.to_owned(),
    };
    let text = text.trim();
    let decoded;
    let text = match text.strip_prefix(PAIR_URL) {
        Some(query) => {
            let value = (query.split('&'))
                .find_map(|pair| pair.strip_prefix("link="))
                .ok_or_else(|| invalid("the URL has no link"))?;
            decoded = percent_decode(value).ok_or_else(|| invalid("the link is not valid"))?;
            decoded.as_str()
        }
        None => text,
    };
    Link::parse(text).map_err(|fault| invalid(fault.text()))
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

/// The store of a host's callback: the state crosses as its bytes, so a host
/// puts them in its keychain.
struct CallbackStore(Arc<dyn PairingStorage>);

impl Store for CallbackStore {
    fn save(&self, state: &State, _replace: bool) -> Result<(), String> {
        self.0.save(state.to_bytes()).map_err(|e| e.to_string())
    }

    fn load(&self, name: &str) -> Result<Option<State>, String> {
        let Some(bytes) = self.0.load(name.to_owned()).map_err(|e| e.to_string())? else {
            return Ok(None);
        };
        parse_state(bytes).map(Some)
    }
}

/// The routes of the network layer; a route with no host is refused, so
/// nothing goes on the wire.
fn routes(fallbacks: Vec<Route>) -> Result<Vec<helyx_client_net::Route>, NetError> {
    (fallbacks.into_iter())
        .map(|route| match route.host.trim() {
            "" => Err(NetError::Invalid {
                reason: "a fallback route has no host".to_owned(),
            }),
            host => Ok((host.to_owned(), route.port)),
        })
        .collect()
}

fn permission_mode(mode: PermissionMode) -> operation::PermissionMode {
    match mode {
        PermissionMode::Supervised => operation::PermissionMode::Supervised,
        PermissionMode::AutoAcceptEdits => operation::PermissionMode::AutoAcceptEdits,
        PermissionMode::Auto => operation::PermissionMode::Auto,
        PermissionMode::FullAccess => operation::PermissionMode::FullAccess,
    }
}

fn interaction_mode(mode: InteractionMode) -> operation::InteractionMode {
    match mode {
        InteractionMode::Default => operation::InteractionMode::Default,
        InteractionMode::Plan => operation::InteractionMode::Plan,
    }
}

fn organize(action: OrganizeAction) -> operation::Organize {
    match action {
        OrganizeAction::Pin => operation::Organize::Pin,
        OrganizeAction::Unpin => operation::Organize::Unpin,
        OrganizeAction::Snooze { until } => operation::Organize::Snooze(until),
        OrganizeAction::Unsnooze => operation::Organize::Unsnooze,
        OrganizeAction::Settle => operation::Organize::Settle,
        OrganizeAction::Reopen => operation::Organize::Reopen,
        OrganizeAction::Archive => operation::Organize::Archive,
        OrganizeAction::MarkRead { seq } => operation::Organize::MarkRead(seq),
    }
}

fn parse_state(bytes: Vec<u8>) -> Result<State, String> {
    let text = String::from_utf8(bytes).map_err(|_| "the state is not valid".to_owned())?;
    State::from_bytes(&text).ok_or_else(|| "the state is not valid".to_owned())
}

/// Coalesces rapid streaming updates from the network thread to ~30 Hz before
/// cloning the snapshot across UniFFI, while flushing immediately when idle,
/// on turn end, on connection/ask changes, or when outcomes/replies are pending.
fn emit_snapshots(
    shared: Arc<Mutex<Shared>>,
    changes: Receiver<()>,
    listener: Arc<dyn NetListener>,
) {
    let mut last_emit: Option<Instant> = None;
    let mut last_line = String::new();
    let mut last_asks: usize = 0;
    let mut pending = false;

    loop {
        let signal = match (pending, last_emit) {
            (true, Some(at)) => {
                let wait = SNAPSHOT_COALESCE.saturating_sub(at.elapsed());
                match changes.recv_timeout(wait) {
                    Ok(()) => Some(()),
                    Err(RecvTimeoutError::Timeout) => None,
                    Err(RecvTimeoutError::Disconnected) => {
                        let snapshot = {
                            let mut guard = shared.lock().unwrap_or_else(PoisonError::into_inner);
                            convert::snapshot(&mut guard)
                        };
                        let _ = listener.on_snapshot(snapshot);
                        break;
                    }
                }
            }
            _ => match changes.recv() {
                Ok(()) => Some(()),
                Err(_) => break,
            },
        };

        if signal.is_none() {
            pending = false;
            let snapshot = {
                let mut guard = shared.lock().unwrap_or_else(PoisonError::into_inner);
                last_line.clone_from(&guard.line);
                last_asks = guard
                    .followed
                    .as_deref()
                    .and_then(|id| guard.client.state(id))
                    .map_or(0, |state| state.asks.len());
                convert::snapshot(&mut guard)
            };
            last_emit = Some(Instant::now());
            let _ = listener.on_snapshot(snapshot);
            continue;
        }

        let due = last_emit.is_none_or(|at| at.elapsed() >= SNAPSHOT_COALESCE);
        let snapshot = {
            let mut guard = shared.lock().unwrap_or_else(PoisonError::into_inner);
            let (running, asks_len) = guard
                .followed
                .as_deref()
                .and_then(|id| guard.client.state(id))
                .map_or((false, 0), |state| (state.running, state.asks.len()));
            let line_changed = guard.line != last_line;
            let asks_changed = asks_len != last_asks;
            let has_events =
                !guard.outcomes.is_empty() || !guard.git.is_empty() || !guard.replies.is_empty();
            let immediate = !running || line_changed || asks_changed || has_events;
            if due || immediate {
                last_line.clone_from(&guard.line);
                last_asks = asks_len;
                Some(convert::snapshot(&mut guard))
            } else {
                None
            }
        };

        if let Some(snapshot) = snapshot {
            pending = false;
            last_emit = Some(Instant::now());
            let _ = listener.on_snapshot(snapshot);
        } else {
            pending = true;
        }
    }
}

/// Starts the network thread of `server`, with `store` for the state of a
/// pairing, and gives the object of the host.
fn start(
    server: Server,
    store: Option<Arc<dyn Store>>,
    listener: Arc<dyn NetListener>,
) -> Arc<Connection> {
    let shared = Arc::new(Mutex::new(Shared::new()));
    let (commands, receive) = channel();
    let (changed, changes) = sync_channel::<()>(1);
    let emitter_shared = shared.clone();
    let emitter = std::thread::spawn(move || {
        emit_snapshots(emitter_shared, changes, listener);
    });
    // One slot: a change that finds it full is already covered by the next read.
    let notify = move || {
        let _ = changed.try_send(());
    };
    let thread = std::thread::spawn(move || {
        // A binding host gives one server: every connection of the thread
        // reaches it.
        let source = move || Ok::<_, String>(server.clone());
        helyx_client_net::run(&source, store.as_deref(), &shared, &receive, &notify);
    });
    Arc::new(Connection {
        commands: Mutex::new(Some(commands)),
        thread: Mutex::new(Some(thread)),
        emitter: Mutex::new(Some(emitter)),
        next_send: AtomicU64::new(1),
    })
}
