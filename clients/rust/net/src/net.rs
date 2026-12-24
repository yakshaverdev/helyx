//! The network thread: one WebSocket to the server at a time, driven by
//! `helyx_client_core::client::Client`. A host reads `Shared` and sends
//! `Command`s; the thread calls `notify` after each change (`docs/features/
//! client-kit.md`, "The network layer").
//!
//! Every wait of a connection after its TCP connect is a deadline of its
//! socket, which a watchdog thread holds (`socket::Watchdog`). An operation
//! goes as a typed `Operation` of the core, and its line in `Shared` shows
//! its state: pending, ok, the error of the server, or unknown when the
//! connection ended before its reply (ADR 0006 §4). A numbered send (of the
//! composer, or the answer of an ask) also gets one outcome in `outcomes`:
//! `Pending`, `Ok`, or `Failed` with a reason, so the host empties its
//! composer on `ok` and shows an ask again when its answer failed.

use crate::send::{SendId, SendOutcome};
use crate::server::{Route, Server};
use crate::socket::{Transport, WAITS, Waits, Watchdog};
use crate::state::Store;
use helyx_client_core::client::{Client, Follow, Hold, Next, Output, Refusal, UNAUTHORIZED, Wait};
use helyx_client_core::frame::{LiveSession, Provider, Reply, SavedSession, Worktree};
use helyx_client_core::json::{SERVER_FRAME_BYTES, object};
use helyx_client_core::link::Link;
use helyx_client_core::operation::{MAX_LIMIT, Operation, Saved};
use helyx_client_core::vocabulary::head;
use std::io::ErrorKind;
use std::sync::Mutex;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, TryRecvError};
use std::time::Instant;
use tungstenite::error::ProtocolError;
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Error, Message, WebSocket};

/// A source of the server that the network thread connects to. The thread
/// asks it before each connection, so a server that restarted at another
/// port and with another token is found again; the host reads its data folder
/// again, or gives its fixed server. An error is the line of a failed open,
/// which the thread shows and retries (`docs/features/client-kit.md`, "The
/// network layer").
pub type Source = dyn Fn() -> Result<Server, String> + Send + Sync;

/// Maximum server frame size accepted during the handshake (before `welcome`).
const HANDSHAKE_FRAME_BYTES: usize = 65_536;

/// The request lines that the host keeps: the pending ones stay, so a
/// request in flight is never dropped from the list.
pub const MAX_LINES: usize = 12;
/// The line of a refusal that says that the 16 request places of the
/// connection are taken.
pub const BUSY: &str = "16 requests are in flight";
/// The bytes of a saved prompt that the host keeps for its list: the rest
/// of a prompt of up to 65,536 bytes is not drawn.
pub const MAX_PROMPT_BYTES: usize = 200;
/// The bytes of the text of a message that its request line names.
const MAX_LABEL_BYTES: usize = 40;
/// The line of a request that the client refused before it went.
const NOT_SENT: &str = "not sent";
/// The outcomes that the host has not read yet: at most two for each send
/// that the input holds (one composer send and the hidden answers), and the
/// host reads them all at each change. A host that never reads stops the
/// queue at this bound.
const MAX_OUTCOMES: usize = 64;
/// The git replies that wait for the host (`Shared::git`).
const MAX_GIT_REPLIES: usize = 8;
/// The tool/helper replies (`aside`, `handoff`, `sessions.search`, `voice.transcribe`)
/// that wait for the host (`Shared::replies`).
const MAX_REPLIES: usize = 16;
/// The worktrees that the host keeps (`Shared::worktrees`): an older one
/// drops first.
const MAX_WORKTREES: usize = 256;

/// What the host asks.
#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    /// Follow this session, and stop following the one before.
    Follow(String),
    /// Send an operation of the host: a prompt, a steer, a follow-up, an
    /// abort, the answer of an ask, a start, or a resume. `send` is the
    /// number of the send that the host waits for the outcome of, when it
    /// is one: a send of the composer or the answer of an ask.
    Operation {
        send: Option<SendId>,
        operation: Operation,
    },
    /// A page of the saved sessions; `after` is the `next` of the page
    /// before, or none for the first page.
    Saved { after: Option<String> },
    /// Ask the live sessions of the server now, as the welcome of a
    /// connection with no records feed does. With a feed the list comes from
    /// the feed, and this command sends nothing.
    Live,
    /// The worktrees of the repository of this folder, with no request line:
    /// the host asks them for the badges of its rows, and the reply fills
    /// `Shared::worktrees`.
    Worktrees(String),
    /// The host is active again: a socket that a suspend left dead is
    /// dropped, and the next connection starts on the path of a lost
    /// connection (`became_active`).
    BecameActive,
    /// Shuts down the network thread immediately, regardless of connection
    /// phase (handshake, connected, or reconnect pause).
    Stop,
}

/// Tells the network thread to shut down immediately.
pub fn stop(commands: &Sender<Command>) {
    let _ = commands.send(Command::Stop);
}

/// Tells the network thread that the host is active again, as the iOS rule of
/// `docs/features/client-kit.md`, "The rule of the active app", has it: a
/// suspended app can lose its sockets with no close, so the layer drops the
/// one that it holds and connects again on the path of a lost connection. The
/// socket drops at the next step of the thread, within the poll of its socket,
/// and the next connection waits the pause of the reconnect.
pub fn became_active(commands: &Sender<Command>) {
    let _ = commands.send(Command::BecameActive);
}

/// The state of one request in the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RequestState {
    /// Sent, and the server has not answered.
    Pending,
    /// The server answered `ok`.
    Ok,
    /// The server answered with this error, or the client refused the
    /// request before it went, which `code` says as `not sent`.
    Error { code: String, text: String },
    /// The connection ended before the reply: the result is unknown, and the
    /// user decides whether to send it again (ADR 0006 §4).
    Unknown,
}

impl RequestState {
    pub fn text(&self) -> String {
        match self {
            RequestState::Pending => "pending".into(),
            RequestState::Ok => "ok".into(),
            RequestState::Error { code, text } => format!("{code}: {text}"),
            RequestState::Unknown => {
                "unknown: the reply was lost, send it again if you wish".into()
            }
        }
    }
}

/// One request of the host, as its status line shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct RequestLine {
    pub id: String,
    /// The op as it went on the wire: the name of a custom one too.
    pub op: String,
    /// The op and a short text, for a person.
    pub label: String,
    pub state: RequestState,
    /// The number of the send that this request is, when the host waits
    /// for its outcome.
    pub send: Option<SendId>,
}

impl RequestLine {
    /// The line that the host draws.
    pub fn text(&self) -> String {
        format!("{} · {}", self.label, self.state.text())
    }
}

/// What the host shows.
#[derive(Debug)]
pub struct Shared {
    pub client: Client,
    /// The live sessions of the server, from `sessions.live`: the list of a
    /// connection with no records feed, and empty on a server with a Hub.
    pub live: Vec<LiveSession>,
    /// Whether the connection has the records feed: a server with a Hub
    /// answers `records.subscribe`, and the window takes its list from
    /// `client.records()`. False on a server with no Hub, whose list is
    /// `live`. A `records_end` and a new connection keep it true, with the
    /// rows of the last reply, until the next reply replaces them; an error
    /// reply that is not transient makes it false.
    pub records: bool,
    /// The session that the host follows.
    pub followed: Option<String>,
    /// One line of the state of the connection.
    pub line: String,
    /// The saved sessions, newest first, with each prompt cut for the list.
    pub saved: Vec<SavedSession>,
    /// The `next` of the last page of saved sessions, when more exist.
    pub saved_next: Option<String>,
    /// The requests of the host, oldest first.
    pub requests: Vec<RequestLine>,
    /// The outcome of each numbered send that the client took, answered, or
    /// lost: the host drains it and settles its composer or its ask.
    pub outcomes: Vec<(SendId, SendOutcome)>,
    /// The `ok` replies of the git ops (`git.diff`, `git.commit`,
    /// `git.push`), oldest first, at most `MAX_GIT_REPLIES`: the host drains
    /// them into its Diff & Git drawer. An error comes as the outcome of the
    /// numbered send.
    pub git: Vec<(Option<SendId>, Reply)>,
    /// The `ok` replies of helper ops (`session.aside`, `session.handoff`,
    /// `sessions.search`, `voice.transcribe`, the checkpoint ops, the pair
    /// ops, and the custom ops), oldest first, at most
    /// `MAX_REPLIES`: the host drains them to show side chats, handoff drafts,
    /// search hits, or transcripts, or to give a product the result of its
    /// op by the number of its send.
    pub replies: Vec<(Option<SendId>, Reply)>,
    /// The provider plugins of the server and their models, from the
    /// `providers.list` that each welcome asks.
    pub providers: Vec<Provider>,
    /// Enabled extension names advertised by the connected server in `welcome.extensions`.
    pub extensions: Vec<String>,
    /// The worktrees of the `worktrees.list` replies, one for each path, at
    /// most `MAX_WORKTREES`.
    pub worktrees: Vec<Worktree>,
    /// The host asked for the saved sessions on this run.
    saved_asked: bool,
    /// The page of saved sessions on its way: the id of its request, and
    /// whether it appends. One at a time, so two pages cannot replace and
    /// append the list in the wrong order.
    saved_page: Option<(String, bool)>,
    /// True once a `Kind::Pairing` handshake saved its state to `Store`.
    pub pairing_saved: bool,
}

impl Shared {
    pub fn new() -> Shared {
        Shared {
            client: Client::new(),
            live: vec![],
            records: false,
            followed: None,
            line: "connecting".into(),
            saved: vec![],
            saved_next: None,
            requests: vec![],
            outcomes: vec![],
            git: vec![],
            replies: vec![],
            providers: vec![],
            extensions: vec![],
            worktrees: vec![],
            saved_asked: false,
            saved_page: None,
            pairing_saved: false,
        }
    }

    /// Gives the outcome of a numbered send to the host, within the bound.
    fn outcome(&mut self, send: SendId, outcome: SendOutcome) {
        self.outcomes.push((send, outcome));
        if self.outcomes.len() > MAX_OUTCOMES {
            self.outcomes.remove(0);
        }
    }

    /// Records a request that the client took: its line, and its send as
    /// pending.
    fn sent(&mut self, id: String, op: &str, label: String, send: Option<SendId>) {
        self.requests.push(RequestLine {
            id,
            op: op.to_owned(),
            label,
            state: RequestState::Pending,
            send,
        });
        if let Some(send) = send {
            self.outcome(send, SendOutcome::Pending);
        }
        self.trim();
    }

    /// Records a request that the client refused before it went: its line is
    /// an `Error` with `not sent`, and its send failed with that reason.
    fn refused(&mut self, op: &str, label: String, send: Option<SendId>, reason: String) {
        self.requests.push(RequestLine {
            id: String::new(),
            op: op.to_owned(),
            label,
            state: RequestState::Error {
                code: NOT_SENT.into(),
                text: reason.clone(),
            },
            send,
        });
        if let Some(send) = send {
            self.outcome(send, SendOutcome::Failed(reason));
        }
        self.trim();
    }

    /// The server answered the request `id`: its line takes the result.
    fn answered(&mut self, id: &str, result: &Result<Reply, (String, String)>) -> Option<SendId> {
        // The ids of a connection count from 0, and only a request of the
        // current connection waits, so a pending line is the one.
        let line = self
            .requests
            .iter_mut()
            .find(|line| line.id == id && line.state == RequestState::Pending)?;
        line.state = match result {
            Ok(_) => RequestState::Ok,
            Err((code, text)) => RequestState::Error {
                code: code.clone(),
                text: text.clone(),
            },
        };
        let send = line.send;
        self.trim();
        if let Some(send) = send {
            let outcome = match result {
                Ok(_) => SendOutcome::Ok,
                Err((code, text)) => SendOutcome::Failed(format!("{code}: {text}")),
            };
            self.outcome(send, outcome);
        }
        send
    }

    /// A custom request exceeded its local timeout: its in-flight slot was
    /// recovered and its numbered send failed.
    fn expired(&mut self, id: &str) {
        let send = self
            .requests
            .iter_mut()
            .find(|line| line.id == id && line.state == RequestState::Pending)
            .map(|line| {
                line.state = RequestState::Unknown;
                line.send
            });
        if let Some(Some(send)) = send {
            self.outcome(send, SendOutcome::Failed("request timed out".into()));
        }
    }

    /// The connection ended with these requests in flight: each line is
    /// `Unknown`, and its numbered send failed with a lost reply (ADR 0006
    /// §4). None of them goes again.
    fn unknown(&mut self, lost: &[&str]) {
        for id in lost {
            let found = self
                .requests
                .iter_mut()
                .find(|line| line.id == *id && line.state == RequestState::Pending)
                .map(|line| {
                    line.state = RequestState::Unknown;
                    (line.op == "sessions.saved", line.send)
                });
            if let Some((saved, send)) = found {
                if let Some(send) = send {
                    self.outcome(send, SendOutcome::Failed("the reply was lost".into()));
                }
                if saved {
                    self.saved_page = None;
                }
            }
        }
    }

    /// Takes the worktrees of a `worktrees.list`: each replaces the one of
    /// its path, within the bound.
    fn keep_worktrees(&mut self, worktrees: Vec<Worktree>) {
        for worktree in worktrees {
            self.worktrees.retain(|old| old.path != worktree.path);
            self.worktrees.push(worktree);
        }
        let over = self.worktrees.len().saturating_sub(MAX_WORKTREES);
        self.worktrees.drain(..over);
    }

    /// Drops the oldest answered line past `MAX_LINES`; a pending one stays.
    fn trim(&mut self) {
        while self.requests.len() > MAX_LINES {
            match (self.requests.iter()).position(|line| line.state != RequestState::Pending) {
                Some(at) => {
                    self.requests.remove(at);
                }
                None => break,
            }
        }
    }
}

impl Default for Shared {
    fn default() -> Shared {
        Shared::new()
    }
}

/// The text of a refusal of the client, for a person: what did not go and
/// why.
fn refusal_text(refusal: &Refusal) -> String {
    match refusal {
        Refusal::NotReady => "the connection is not ready".into(),
        Refusal::Busy => BUSY.into(),
        Refusal::TooManySubscriptions => "16 sessions are followed".into(),
        Refusal::TooLarge => "the request is over its size".into(),
        Refusal::Subscription => "a subscription goes another way".into(),
    }
}

/// Runs connections until one ends with `Next::Stop`, or the host is gone
/// at the end of one, and gives its line. `source` gives the server of each
/// connection; when it fails, the line is its error and the thread waits the
/// pause and asks again, with no end while the host lives, also before the
/// first welcome (`docs/features/client-kit.md`, "The network layer").
/// `store` saves the state of a pairing at its `welcome`; a server that is
/// not a pairing ignores it.
pub fn run(
    source: &Source,
    store: Option<&dyn Store>,
    shared: &Mutex<Shared>,
    commands: &Receiver<Command>,
    notify: &dyn Fn(),
) -> String {
    run_with(source, store, shared, commands, notify, WAITS)
}

/// Pairs with the server of `link`, saves its state at the `welcome`, and
/// runs the same connection as a client of the paired server
/// (`docs/features/client-kit.md`, "A remote server"). Gives the line that
/// ends the thread.
pub fn run_pair(
    link: &Link,
    store: &dyn Store,
    shared: &Mutex<Shared>,
    commands: &Receiver<Command>,
    notify: &dyn Fn(),
) -> String {
    run_pair_with(link, store, shared, commands, notify, WAITS)
}

/// `run_pair` with other waits, for tests.
pub fn run_pair_with(
    link: &Link,
    store: &dyn Store,
    shared: &Mutex<Shared>,
    commands: &Receiver<Command>,
    notify: &dyn Fn(),
    waits: Waits,
) -> String {
    match Server::pair(link, store) {
        Ok(server) => {
            // The pairing keeps its server: its state is saved at the welcome
            // of the first connection, and the later ones carry the key.
            let source = move || Ok::<Server, String>(server.clone());
            let source: &Source = &source;
            run_with(source, Some(store), shared, commands, notify, waits)
        }
        Err(line) => line,
    }
}

/// `run` with other waits, for tests.
pub fn run_with(
    source: &Source,
    store: Option<&dyn Store>,
    shared: &Mutex<Shared>,
    commands: &Receiver<Command>,
    notify: &dyn Fn(),
    waits: Waits,
) -> String {
    // The first connection of a pairing carries the bootstrap token; a
    // connection after the state is saved carries the key alone.
    let mut saved = false;
    // Persisted across reconnects even when `source()` clones the initial `Server`.
    let mut pinned_bundle_key: Option<String> = None;
    loop {
        let (next, line) = match source() {
            // Each route of the server in turn, until one opens: a route that
            // does not open (no TCP connect, no TLS, no upgrade) costs no
            // pause, and the lines of the routes that failed join in one.
            Ok(server) => {
                let mut failed = vec![];
                let mut last = (Next::Stop, String::new());
                for route in server.routes() {
                    let pairing = server.is_pairing() && !saved;
                    let (next, line, stored, opened) = connection(
                        &server,
                        &route,
                        store,
                        pairing,
                        &mut pinned_bundle_key,
                        shared,
                        commands,
                        notify,
                        waits,
                    );
                    saved |= stored;
                    if opened {
                        last = (next, line);
                        break;
                    }
                    failed.push(line);
                    last = (next, failed.join("; "));
                }
                last
            }
            // A server that is down has no file, or a stale one: the error of
            // the read is the line, and the thread waits the pause and asks
            // again. Only the host ends it, also before the first welcome; a
            // source that gives a server keeps the rules of a failed first
            // connect.
            Err(line) => (Next::Reconnect, line),
        };

        shared.lock().unwrap().line = line.clone();
        notify();
        let gone = host_gone(shared, commands);
        // A command that the host sent between connections shows its line.
        notify();
        if next == Next::Stop || gone {
            return line;
        }
        // The pause before the next connection is a wait on the commands, so a
        // host that goes during it ends the loop with no new connection. A
        // command that comes is kept for the next connection, as one that
        // comes between connections is.
        match commands.recv_timeout(waits.pause) {
            Ok(Command::Stop) => return line,
            Ok(Command::BecameActive) => {
                if host_gone(shared, commands) {
                    return line;
                }
            }
            Ok(command) => {
                drop(apply(&mut shared.lock().unwrap(), command));
                notify();
                if host_gone(shared, commands) {
                    return line;
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return line,
        }
    }
}

type Socket = WebSocket<Transport>;

/// The kind of a connection, for the line of a refusal.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    /// A local server, which proves the server token.
    Local,
    /// The first connection of a pairing.
    Pairing,
    /// A paired client.
    Paired,
}

impl Kind {
    /// The line of a `4401`: the server refused the credential.
    fn refused(self) -> &'static str {
        match self {
            Kind::Local => "the server refused the token",
            Kind::Pairing => "the server refused the link",
            Kind::Paired => {
                "the server closed this app: another connection uses its name, or it was revoked"
            }
        }
    }
}

/// One connection at `route`: what comes next, its line, whether its
/// `welcome` saved the state of a pairing, and whether it opened.
#[allow(clippy::too_many_arguments)]
fn connection(
    server: &Server,
    route: &Route,
    store: Option<&dyn Store>,
    pairing: bool,
    pinned_bundle_key: &mut Option<String>,
    shared: &Mutex<Shared>,
    commands: &Receiver<Command>,
    notify: &dyn Fn(),
    waits: Waits,
) -> (Next, String, bool, bool) {
    let kind = match (server, pairing) {
        (Server::Local { .. }, _) => Kind::Local,
        (Server::Remote { .. }, true) => Kind::Pairing,
        (Server::Remote { .. }, false) => Kind::Paired,
    };
    let (mut ws, watchdog) = match open(server, route, waits) {
        Ok(opened) => opened,
        Err(text) => {
            let next = close(shared, None);
            let line = format!(
                "could not connect to {}: {text}",
                server.url_at(&route.0, route.1)
            );
            return (next, line, false, false);
        }
    };
    shared
        .lock()
        .unwrap()
        .client
        .connect(server.credential(pairing));

    let mut welcomed = false;
    let mut stored = false;
    if pinned_bundle_key.is_none() {
        *pinned_bundle_key = server.state().and_then(|s| s.bundle_key.clone());
    }
    // The records feed of this connection: whether a subscription is
    // wanted, the id of the one in flight, and when the pause after a feed
    // end or a transient error allows the next. One request is in flight at
    // most.
    let mut records_wanted = false;
    let mut records_request: Option<String> = None;
    let mut records_at: Option<Instant> = None;
    let mut custom_deadlines: Vec<(String, Instant)> = vec![];

    // The end of the connection after an I/O or deadline error: a lost
    // connection that reconnects if the handshake already completed.
    let ended = |welcomed: bool| {
        let next = close(shared, None);
        let line = match (watchdog.fired(), welcomed, next) {
            (true, false, _) => format!(
                "the server did not answer in {} ms",
                waits.welcome.as_millis()
            ),
            (_, _, Next::Reconnect) => "reconnecting".into(),
            (_, _, Next::Stop) => "the connection ended".into(),
        };
        (next, line)
    };
    loop {
        if !custom_deadlines.is_empty() {
            let now = Instant::now();
            let mut expired_any = false;
            let mut guard = shared.lock().unwrap();
            custom_deadlines.retain(|(id, at)| {
                if now >= *at {
                    if guard.client.expire_custom(id) {
                        guard.expired(id);
                        expired_any = true;
                    }
                    false
                } else {
                    true
                }
            });
            drop(guard);
            if expired_any {
                notify();
            }
        }
        // The subscribe that waits for a free place, or for the pause after
        // the end of the feed.
        if records_wanted && records_request.is_none() {
            let due = records_at.is_none_or(|at| Instant::now() >= at);
            if due && let Some((id, frames)) = records_subscribe(&mut shared.lock().unwrap()) {
                records_at = None;
                records_request = Some(id);
                records_wanted = false;
                if send(&mut ws, &watchdog, waits, frames).is_err() {
                    let (next, line) = ended(welcomed);
                    return (next, line, stored, true);
                }
            }
        }
        loop {
            match commands.try_recv() {
                Ok(Command::Stop) => {
                    let _ = close(shared, None);
                    return (Next::Stop, "the connection ended".into(), stored, true);
                }
                // A socket that a suspend of the host left dead ends as a lost
                // connection does, once the server answered the handshake: a
                // wake-up before it names no dead socket, so it is dropped.
                Ok(Command::BecameActive) => {
                    if welcomed {
                        let (next, line) = ended(welcomed);
                        return (next, line, stored, true);
                    }
                }
                Ok(command) => {
                    let is_custom = matches!(
                        &command,
                        Command::Operation { operation, .. } if operation.is_custom()
                    );
                    let (frames, custom_id) = {
                        let mut guard = shared.lock().unwrap();
                        let frames = apply(&mut guard, command);
                        let id = if is_custom && !frames.is_empty() {
                            guard.requests.last().map(|line| line.id.clone())
                        } else {
                            None
                        };
                        (frames, id)
                    };
                    if let Some(id) = custom_id {
                        custom_deadlines.push((id, Instant::now() + waits.custom_timeout));
                    }
                    if send(&mut ws, &watchdog, waits, frames).is_err() {
                        let (next, line) = ended(welcomed);
                        return (next, line, stored, true);
                    }
                }
                Err(TryRecvError::Empty | TryRecvError::Disconnected) => break,
            }
        }
        let text = match ws.read() {
            Ok(Message::Text(text)) => text,
            Ok(Message::Close(frame)) => {
                let code = frame.map(|f| u16::from(f.code));
                let next = close(shared, code);
                let line = match (code, next) {
                    (Some(UNAUTHORIZED), _) => kind.refused(),
                    (_, Next::Reconnect) => "reconnecting",
                    (_, Next::Stop) => "the connection ended",
                };
                return (next, line.into(), stored, true);
            }
            // A reset with no close frame is a lost connection, not a break.
            Err(Error::Protocol(ProtocolError::ResetWithoutClosingHandshake)) => {
                let (next, line) = ended(welcomed);
                return (next, line, stored, true);
            }
            Ok(Message::Binary(_))
            | Err(Error::Capacity(_) | Error::Protocol(_) | Error::Utf8(_)) => {
                let (next, line) = broken(shared, &mut ws);
                return (next, line, stored, true);
            }
            Ok(_) => {
                heard(&watchdog, welcomed, waits);
                continue;
            }
            Err(Error::Io(e))
                if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) =>
            {
                // Sends the pong of a ping that a read took.
                let _ = ws.flush();
                continue;
            }
            Err(_) => {
                let (next, line) = ended(welcomed);
                return (next, line, stored, true);
            }
        };
        heard(&watchdog, welcomed, waits);
        let mut guard = shared.lock().unwrap();
        let Ok(outputs) = guard.client.receive(text.as_str()) else {
            drop(guard);
            let (next, line) = broken(shared, &mut ws);
            return (next, line, stored, true);
        };
        let mut frames = vec![];
        for output in outputs {
            match output {
                Output::Send(text) => frames.push(text),
                Output::Welcome => {
                    welcomed = true;
                    ws.set_config(|cfg| {
                        cfg.max_message_size = Some(SERVER_FRAME_BYTES);
                        cfg.max_frame_size = Some(SERVER_FRAME_BYTES);
                    });
                    watchdog.mark_welcomed(waits.silence);
                    // The state goes before any other frame of the
                    // connection, so the first use needs no second one. A
                    // save that fails stops the thread: the link is used at
                    // the server, and only a new link pairs again.
                    if kind == Kind::Pairing && !stored {
                        let state = server.state().expect("a pairing has a state").clone();
                        let store = store.expect("a pairing saves its state");
                        drop(guard);
                        let result = store.save(&state, true);
                        guard = shared.lock().unwrap();
                        match result {
                            Ok(()) => {
                                stored = true;
                                guard.pairing_saved = true;
                            }
                            Err(reason) => {
                                drop(guard);
                                let _ = ws.close(None);
                                let _ = close(shared, None);
                                let line = format!(
                                    "the link is used; make a new link and pair again: {reason}"
                                );
                                return (Next::Stop, line, false, true);
                            }
                        }
                    }
                    guard.line = "connected".into();
                    guard.extensions = guard.client.extensions().to_vec();
                    // The records feed first: a server with a Hub answers
                    // it, and then no `sessions.live` goes on this
                    // connection. A server with no Hub answers `unknown_op`,
                    // and the live list follows at that reply.
                    records_wanted = true;
                    if let Some((id, subscribe)) = records_subscribe(&mut guard) {
                        records_request = Some(id);
                        records_wanted = false;
                        frames.extend(subscribe);
                    }
                    if !guard.saved_asked {
                        guard.saved_asked = true;
                        frames.extend(saved(&mut guard, None));
                    }
                    // The providers and their models, with no line: the
                    // host did not ask, and a refusal waits for the next
                    // welcome.
                    if let Ok((_, providers)) = guard.client.perform(Operation::providers_list()) {
                        frames.extend(providers);
                    }
                }
                Output::Refused(n) => {
                    drop(guard);
                    let _ = ws.close(None);
                    let next = close(shared, None);
                    return (
                        next,
                        format!("the server speaks protocol {n}: update the app"),
                        stored,
                        true,
                    );
                }
                Output::Failed {
                    session, op, code, ..
                } => {
                    guard.line = format!("{op} of {session}: {code}");
                }
                Output::Reply { id, result } => {
                    custom_deadlines.retain(|(pending, _)| pending != &id);
                    if records_request.as_deref() == Some(id.as_str()) {
                        // The reply of the records subscription: its list is
                        // the host's, and it has no request line.
                        records_request = None;
                        match &result {
                            Err((code, _)) if code == "unknown_op" => {
                                // The server has no Hub: the rest of this
                                // connection keeps the path of `sessions.live`.
                                guard.records = false;
                                frames.extend(live(&mut guard));
                            }
                            // The Hub is full or does not answer now (after
                            // its restart, for example): ask again after the
                            // pause, and keep the list as it is.
                            Err((code, _)) if code == "busy" || code == "timeout" => {
                                records_wanted = true;
                                records_at = Some(Instant::now() + waits.pause);
                            }
                            Err((code, text)) => {
                                guard.records = false;
                                guard.line = format!("records.subscribe: {code}: {text}");
                            }
                            // An ok reply comes as `RecordsChanged`.
                            Ok(_) => {}
                        }
                        continue;
                    }
                    let result = match result {
                        Ok(Reply::MobileManifest(manifest_json)) => {
                            match helyx_client_core::frame::manifest_public_key(&manifest_json) {
                                None => Err((
                                    "invalid_key".into(),
                                    "the mobile manifest has no signing key".into(),
                                )),
                                Some(key) => match pinned_bundle_key.as_deref() {
                                    Some(expected) if expected != key.as_str() => Err((
                                        "invalid_key".into(),
                                        "the mobile bundle signing key does not match the pinned key"
                                            .into(),
                                    )),
                                    Some(_) => Ok(Reply::MobileManifest(manifest_json)),
                                    None => {
                                        if let (Some(state), Some(store)) = (server.state(), store) {
                                            let mut updated = state.clone();
                                            updated.bundle_key = Some(key.clone());
                                            drop(guard);
                                            let saved_pin = store.save(&updated, true);
                                            guard = shared.lock().unwrap();
                                            if let Err(reason) = saved_pin {
                                                Err((
                                                    "invalid_key".into(),
                                                    format!("could not pin mobile signing key: {reason}"),
                                                ))
                                            } else {
                                                *pinned_bundle_key = Some(key);
                                                Ok(Reply::MobileManifest(manifest_json))
                                            }
                                        } else {
                                            *pinned_bundle_key = Some(key);
                                            Ok(Reply::MobileManifest(manifest_json))
                                        }
                                    }
                                },
                            }
                        }
                        other => other,
                    };
                    let send = guard.answered(&id, &result);
                    // The reply ends the page on its way, ok or not: the mode
                    // belongs to this request, not to the latest one.
                    let current = (guard.saved_page.as_ref()).is_some_and(|(page, _)| page == &id);
                    let page = match current {
                        true => guard.saved_page.take(),
                        false => None,
                    };
                    match result {
                        Ok(Reply::SessionsLive(live)) => guard.live = live,
                        Ok(Reply::SessionsSaved { items, next }) => {
                            let append = page.is_some_and(|(_, append)| append);
                            let items = (items.into_iter())
                                .map(|mut item| {
                                    item.prompt = first_line(&item.prompt, MAX_PROMPT_BYTES);
                                    item
                                })
                                .collect::<Vec<_>>();
                            match append {
                                true => guard.saved.extend(items),
                                false => guard.saved = items,
                            }
                            guard.saved_next = next;
                        }
                        // A start or a resume: the host follows the session
                        // that the server made or attached.
                        Ok(Reply::Session(session) | Reply::WorktreeSession { session, .. }) => {
                            frames.extend(follow(&mut guard, &session));
                        }
                        Ok(Reply::Providers(providers)) => guard.providers = providers,
                        Ok(Reply::Worktrees(worktrees)) => guard.keep_worktrees(worktrees),
                        Ok(
                            reply @ (Reply::GitDiff { .. }
                            | Reply::GitCommit(_)
                            | Reply::GitPush(_)),
                        ) => {
                            if guard.git.len() == MAX_GIT_REPLIES {
                                guard.git.remove(0);
                            }
                            guard.git.push((send, reply));
                        }
                        Ok(
                            reply @ (Reply::Aside(_)
                            | Reply::Handoff { .. }
                            | Reply::SessionsSearch(_)
                            | Reply::MobileManifest(_)
                            | Reply::Transcript(_)
                            | Reply::CheckpointsList(_)
                            | Reply::CheckpointsDiff { .. }
                            | Reply::CheckpointsRestore { .. }
                            | Reply::PairCreated { .. }
                            | Reply::PairList { .. }
                            | Reply::PairRevoked
                            | Reply::Custom { .. }),
                        ) => {
                            if guard.replies.len() == MAX_REPLIES {
                                guard.replies.remove(0);
                            }
                            guard.replies.push((send, reply));
                        }
                        _ => {}
                    }
                }
                // The feed's reply or one of its frames: the list in the
                // client changed, and the host reads it there. The reply
                // takes no line, as the request is not the host's.
                Output::RecordsChanged => {
                    guard.records = true;
                    records_request = None;
                    records_wanted = false;
                }
                Output::RecordsEnded => {
                    // The Hub behind the feed ended, and the connection
                    // lives: subscribe again after the pause of a reconnect,
                    // with no end of the connection. The connection keeps its
                    // feed, so `records` stays true.
                    records_request = None;
                    records_wanted = true;
                    records_at = Some(Instant::now() + waits.pause);
                }
                _ => {}
            }
        }
        drop(guard);
        notify();
        if send(&mut ws, &watchdog, waits, frames).is_err() {
            let (next, line) = ended(welcomed);
            return (next, line, stored, true);
        }
    }
}

/// A message was read: after the welcome, the silence starts again. Before
/// it, the deadline of the welcome stands.
fn heard(watchdog: &Watchdog, welcomed: bool, waits: Waits) {
    if welcomed {
        watchdog.heard(waits.silence);
    }
}

/// The TCP connect within its wait, then the TLS handshake of a remote server
/// or the plain socket of a local one, then the upgrade. The watchdog's first
/// read deadline is the wait for `welcome`, and it covers the TLS handshake,
/// the upgrade, and the wait for `welcome` in all.
fn open(server: &Server, route: &Route, waits: Waits) -> Result<(Socket, Watchdog), String> {
    let (host, port) = route;
    let stream = crate::tls::connect(host, *port, waits.connect)?;
    // The OS can buffer a batch of several MiB whole, and then no write waits
    // on the peer; a test that its batch outlasts its deadline caps the
    // buffer here.
    #[cfg(feature = "stub")]
    if let Some(size) = waits.send_buffer {
        socket2::SockRef::from(&stream)
            .set_send_buffer_size(size)
            .map_err(|e| e.to_string())?;
    }
    stream
        .set_read_timeout(Some(waits.poll))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(waits.send))
        .map_err(|e| e.to_string())?;
    let watchdog =
        Watchdog::start(&stream, waits.welcome, waits.poll).map_err(|e| e.to_string())?;
    let progress = watchdog.progress(waits.silence);
    let transport = match server {
        Server::Local { .. } => Transport::plain(stream, progress),
        Server::Remote { state, .. } => match crate::tls::handshake(stream, host, &state.pin) {
            Ok(tls) => Transport::tls(tls, progress),
            Err(text) => {
                return Err(match watchdog.fired() {
                    true => format!("the upgrade took over {} ms", waits.welcome.as_millis()),
                    false => text,
                });
            }
        },
    };
    let config = WebSocketConfig::default()
        .max_message_size(Some(HANDSHAKE_FRAME_BYTES))
        .max_frame_size(Some(HANDSHAKE_FRAME_BYTES));
    // A read of the upgrade that times out is retried until the watchdog
    // shuts the socket down.
    let mut handshake = tungstenite::client::client_with_config(
        server.url_at(host, *port),
        transport,
        Some(config),
    );
    loop {
        match handshake {
            Ok((ws, _)) => return Ok((ws, watchdog)),
            Err(tungstenite::HandshakeError::Interrupted(mid)) => handshake = mid.handshake(),
            Err(tungstenite::HandshakeError::Failure(e)) => {
                return Err(match watchdog.fired() {
                    true => format!("the upgrade took over {} ms", waits.welcome.as_millis()),
                    false => e.to_string(),
                });
            }
        }
    }
}

/// The line of the followed `session` while it waits for a place or its
/// session ended, from the state of its follow (`Client::follow`). A
/// refusal keeps the line of its `Output::Failed`, which names the error; a
/// wait for the connection or for the end of an old subscription keeps the
/// line of the connection.
pub fn follow_line(session: &str, follow: &Follow) -> Option<String> {
    let places = "waits for a free place of the 16 subscriptions";
    match follow {
        Follow::Waiting(Wait::Places { unwanted }) if unwanted.is_empty() => {
            Some(format!("{session} {places}"))
        }
        Follow::Waiting(Wait::Places { unwanted }) => Some(format!(
            "{session} {places}, held by {} that the host does not follow",
            unwanted.join(", ")
        )),
        Follow::Waiting(Wait::Requests) => Some(format!(
            "{session} waits for a free place of the 16 requests"
        )),
        Follow::Held(Hold::Ended) => Some(format!("{session} ended")),
        _ => None,
    }
}

/// Between connections: takes the commands of the host, whose frames go
/// at the next welcome, and gives whether the host is gone, its sender of
/// commands dropped.
fn host_gone(shared: &Mutex<Shared>, commands: &Receiver<Command>) -> bool {
    loop {
        match commands.try_recv() {
            Ok(Command::Stop) => return true,
            // Between connections there is no socket to drop: the wake-up
            // costs nothing, and the thread connects at the pause.
            Ok(Command::BecameActive) => {}
            // No connection takes a frame: the intent goes at the welcome,
            // and an operation is refused with `NotReady` on its line, so
            // nothing that the user asked for is sent without an answer to
            // this.
            Ok(command) => drop(apply(&mut shared.lock().unwrap(), command)),
            Err(TryRecvError::Empty) => return false,
            Err(TryRecvError::Disconnected) => return true,
        }
    }
}

/// One command of the host: its frames.
fn apply(shared: &mut Shared, command: Command) -> Vec<String> {
    match command {
        Command::Follow(session) => {
            let stopped = shared
                .client
                .records()
                .rows()
                .iter()
                .find(|r| r.session == session)
                .map(|r| r.status == helyx_client_core::records::Status::Stopped)
                .unwrap_or_else(|| {
                    shared.saved.iter().any(|s| s.id == session)
                        && !shared.live.iter().any(|s| s.id == session)
                });
            if stopped {
                perform(shared, None, Operation::resume(&session))
            } else {
                follow(shared, &session)
            }
        }
        Command::Operation { send, operation } => perform(shared, send, operation),
        Command::Saved { after } => saved(shared, after),
        Command::Live => live(shared),
        Command::Worktrees(cwd) => worktrees(shared, &cwd),
        // Both callers handle it: a connection ends, and a thread between
        // connections has no socket to drop.
        Command::BecameActive | Command::Stop => vec![],
    }
}

/// The live sessions of the server, asked for now: its frames and the line of
/// its request. A connection with a records feed does not send it.
fn live(shared: &mut Shared) -> Vec<String> {
    if shared.records {
        return vec![];
    }
    let requested = shared.client.request("sessions.live", object([]));
    record(
        shared,
        "sessions.live",
        "sessions.live".into(),
        None,
        requested,
    )
}

/// The `worktrees.list` of `cwd`, with no line: a refusal sends nothing, and
/// the host asks again at the next activity of the folder.
fn worktrees(shared: &mut Shared, cwd: &str) -> Vec<String> {
    (Operation::worktrees_list(cwd).ok())
        .and_then(|operation| shared.client.perform(operation).ok())
        .map_or_else(Vec::new, |(_, frames)| frames)
}

/// The records subscription of the user, with no line of the host: the host
/// did not ask for it, as it does not ask for the live list of a welcome.
/// Gives the id of the request and its frames, or none while the connection
/// has no free place, which the next step of the thread tries again.
fn records_subscribe(shared: &mut Shared) -> Option<(String, Vec<String>)> {
    shared.client.perform(Operation::records_subscribe()).ok()
}

/// Sends an operation of the host and records its line, and the outcome of
/// the send of the composer that it is.
fn perform(shared: &mut Shared, send: Option<SendId>, operation: Operation) -> Vec<String> {
    let op = operation.name().to_owned();
    let label = label(&operation);
    let sent = shared.client.perform(operation);
    record(shared, &op, label, send, sent)
}

/// The line of a request that the client sent or refused: its frames.
fn record(
    shared: &mut Shared,
    op: &str,
    label: String,
    send: Option<SendId>,
    sent: Result<(String, Vec<String>), Refusal>,
) -> Vec<String> {
    match sent {
        Ok((id, frames)) => {
            shared.sent(id, op, label, send);
            frames
        }
        Err(refusal) => {
            shared.refused(op, label, send, refusal_text(&refusal));
            vec![]
        }
    }
}

/// A page of the saved sessions: one at a time, so the replace and the append
/// of two pages cannot cross; the reply replaces the list, or appends at the
/// `next` of the page before.
fn saved(shared: &mut Shared, after: Option<String>) -> Vec<String> {
    if shared.saved_page.is_some() {
        shared.refused(
            "sessions.saved",
            "sessions.saved".into(),
            None,
            "a page of sessions is on the way".into(),
        );
        return vec![];
    }
    let append = after.is_some();
    let operation = Operation::saved(Saved {
        cwd: None,
        after,
        limit: Some(MAX_LIMIT),
    })
    .expect("no folder and a limit within its bound");
    let op = "sessions.saved";
    let label = op.to_owned();
    match shared.client.perform(operation) {
        Ok((id, frames)) => {
            shared.sent(id.clone(), op, label, None);
            shared.saved_page = Some((id, append));
            frames
        }
        Err(refusal) => {
            shared.refused(op, label, None, refusal_text(&refusal));
            vec![]
        }
    }
}

fn follow(shared: &mut Shared, session: &str) -> Vec<String> {
    let mut frames = vec![];
    if let Some(old) = shared.followed.take().filter(|old| old.as_str() != session) {
        frames.extend(shared.client.unsubscribe(&old));
    }
    match shared.client.subscribe(session) {
        Ok(more) => frames.extend(more),
        Err(refusal) => shared.line = format!("could not follow {session}: {refusal:?}"),
    }
    shared.followed = Some(session.to_owned());
    frames
}

/// The line of an operation for a person: its op, and the head of a text.
fn label(operation: &Operation) -> String {
    match operation.text() {
        Some(text) => format!(
            "{} \"{}\"",
            operation.name(),
            first_line(text, MAX_LABEL_BYTES)
        ),
        None => operation.name().to_owned(),
    }
}

/// The first line of `text`, cut to `max` bytes.
fn first_line(text: &str, max: usize) -> String {
    let line = (text.split(['\n', '\r'])).next().unwrap_or("");
    head(line, max).0.to_owned()
}

/// The connection ended: the host's requests in flight are `Unknown`, and
/// the host gets what it does next. The client sends none of them again
/// (ADR 0006 §4).
fn close(shared: &Mutex<Shared>, code: Option<u16>) -> Next {
    let mut guard = shared.lock().unwrap();
    let closed = guard.client.closed(code);
    guard.extensions.clear();
    let lost: Vec<&str> = (closed.unknown.iter()).map(|(id, _)| id.as_str()).collect();
    guard.unknown(&lost);
    closed.next
}

/// Sends `frames` within the send wait in all. The read deadline does not
/// move: the silence counts from the last message read, however many frames
/// go.
fn send(
    ws: &mut Socket,
    watchdog: &Watchdog,
    waits: Waits,
    frames: Vec<String>,
) -> Result<(), Error> {
    if frames.is_empty() {
        return Ok(());
    }
    watchdog.sending(waits.send);
    let sent = frames
        .into_iter()
        .try_for_each(|frame| ws.send(Message::text(frame)));
    watchdog.sent();
    sent
}

fn broken(shared: &Mutex<Shared>, ws: &mut Socket) -> (Next, String) {
    let _ = ws.close(None);
    let _ = ws.flush();
    // A break that the socket found (a binary frame, a frame over the
    // bound, a text that is not UTF-8) is not one that the core saw: it
    // stops all the same.
    close(shared, None);
    (Next::Stop, "the server broke the wire contract".into())
}

#[cfg(test)]
mod tests {
    use super::{
        MAX_LABEL_BYTES, MAX_PROMPT_BYTES, RequestState, Shared, first_line, label, perform,
        refusal_text,
    };
    use crate::send::SendOutcome;
    use helyx_client_core::client::Refusal;
    use helyx_client_core::operation::Operation;

    fn line(shared: &Shared, at: usize) -> &super::RequestLine {
        &shared.requests[at]
    }

    #[test]
    fn a_refused_send_is_a_line_and_keeps_its_text() {
        // No connection: `Client::perform` refuses with `NotReady`.
        let mut shared = Shared::new();
        let frames = perform(
            &mut shared,
            Some(7),
            Operation::prompt("s1", "hello").unwrap(),
        );
        assert!(frames.is_empty());
        assert_eq!(
            line(&shared, 0).state,
            RequestState::Error {
                code: "not sent".into(),
                text: "the connection is not ready".into(),
            }
        );
        assert_eq!(
            shared.outcomes,
            [(7, SendOutcome::Failed("the connection is not ready".into()))]
        );
        assert_eq!(
            line(&shared, 0).text(),
            "prompt \"hello\" · not sent: the connection is not ready"
        );
        assert_eq!(
            refusal_text(&Refusal::TooLarge),
            "the request is over its size"
        );
    }

    #[test]
    fn the_request_lines_keep_twelve_and_never_drop_a_pending_one() {
        let mut shared = Shared::new();
        // Thirteen answered lines: the oldest leaves.
        for n in 0..13 {
            let id = n.to_string();
            shared.sent(id.clone(), "abort", "abort".into(), None);
            shared.answered(&id, &Ok(helyx_client_core::frame::Reply::Empty));
        }
        assert_eq!(shared.requests.len(), 12);
        assert_eq!(line(&shared, 0).id, "1");
        assert_eq!(line(&shared, 11).id, "12");
        // A pending line is kept past the bound, so a request in flight is
        // never dropped from the list.
        shared.sent("p".into(), "abort", "abort".into(), None);
        for n in 13..20 {
            let id = n.to_string();
            shared.sent(id.clone(), "abort", "abort".into(), None);
            shared.answered(&id, &Ok(helyx_client_core::frame::Reply::Empty));
        }
        assert_eq!(shared.requests.len(), 12);
        assert!(
            shared
                .requests
                .iter()
                .any(|line| line.id == "p" && line.state == RequestState::Pending)
        );
    }

    #[test]
    fn a_label_takes_the_first_line_and_forty_bytes() {
        let short = Operation::prompt("s1", "one\ntwo").unwrap();
        assert_eq!(label(&short), "prompt \"one\"");
        // 39 `a` and a two-byte character: the cut lands before the
        // character, at a boundary.
        let long = Operation::prompt("s1", &format!("{}éand more", "a".repeat(39))).unwrap();
        let line = label(&long);
        assert_eq!(line, format!("prompt \"{}\"", "a".repeat(39)));
        assert_eq!(first_line(&"a".repeat(100), MAX_LABEL_BYTES).len(), 40);
    }

    #[test]
    fn selecting_a_saved_session_after_restart_requests_resume_first() {
        let mut shared = Shared::new();
        shared
            .client
            .connect(helyx_client_core::handshake::Credential::none());
        shared
            .client
            .receive(
                r#"{"type":"challenge","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}"#,
            )
            .unwrap();
        shared
            .client
            .receive(r#"{"type":"welcome","protocol":1}"#)
            .unwrap();
        shared.saved.push(helyx_client_core::frame::SavedSession {
            id: "s1".into(),
            cwd: Some("/tmp".into()),
            model: "fake/echo".into(),
            mtime: 1,
            prompt: "q".into(),
        });
        let frames = super::apply(&mut shared, super::Command::Follow("s1".into()));
        assert_eq!(frames.len(), 1);
        assert_eq!(line(&shared, 0).op, "resume");
        assert!(frames[0].contains(r#""id":"s1""#));
    }

    #[test]
    fn a_saved_prompt_is_cut_at_two_hundred_bytes() {
        let at = "a".repeat(65_536);
        assert_eq!(first_line(&at, MAX_PROMPT_BYTES), "a".repeat(200));
        // The first line only, and a cut at a character boundary.
        let lines = format!("one\n{}", "b".repeat(300));
        assert_eq!(first_line(&lines, MAX_PROMPT_BYTES), "one");
        let multibyte = format!("{}émore", "a".repeat(199));
        let cut = first_line(&multibyte, MAX_PROMPT_BYTES);
        assert_eq!(cut, "a".repeat(199));
        assert!(cut.is_char_boundary(cut.len()));
    }

    #[test]
    fn the_outcome_of_each_send() {
        use helyx_client_core::frame::Reply;
        let mut shared = Shared::new();
        // The client took it: pending.
        shared.sent("0".into(), "answer", "answer".into(), Some(4));
        assert_eq!(shared.outcomes, [(4, SendOutcome::Pending)]);
        // An `ok` reply.
        shared.answered("0", &Ok(Reply::Empty));
        assert_eq!(&shared.outcomes[1..], [(4, SendOutcome::Ok)]);
        // An error reply, with the reason that the line shows.
        shared.sent("1".into(), "answer", "answer".into(), Some(5));
        shared.answered("1", &Err(("busy".into(), "x".into())));
        assert_eq!(
            &shared.outcomes[3..],
            [(5, SendOutcome::Failed("busy: x".into()))]
        );
        // A reply lost with the connection.
        shared.sent("2".into(), "answer", "answer".into(), Some(6));
        shared.unknown(&["2"]);
        assert_eq!(
            &shared.outcomes[5..],
            [(6, SendOutcome::Failed("the reply was lost".into()))]
        );
        // A refusal before the request goes.
        let frames = perform(
            &mut shared,
            Some(7),
            Operation::answer(
                "s1",
                "a1",
                helyx_client_core::json::decode(r#"{"decision":"allow"}"#).unwrap(),
            )
            .unwrap(),
        );
        assert!(frames.is_empty());
        assert_eq!(
            shared.outcomes.last(),
            Some(&(7, SendOutcome::Failed("the connection is not ready".into())))
        );
    }

    #[test]
    fn the_outcomes_are_bounded() {
        let mut shared = Shared::new();
        for n in 0..(super::MAX_OUTCOMES as u64 + 10) {
            shared.sent(n.to_string(), "answer", "answer".into(), Some(n));
        }
        assert_eq!(shared.outcomes.len(), super::MAX_OUTCOMES);
        assert_eq!(shared.outcomes[0].0, 10);
        assert_eq!(
            shared.outcomes.last().unwrap().0,
            super::MAX_OUTCOMES as u64 + 9
        );
    }
}
