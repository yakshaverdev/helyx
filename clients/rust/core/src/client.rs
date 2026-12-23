//! The wire client of one server, with no I/O (`docs/features/client-kit.md`,
//! slice 3). The host opens a WebSocket, calls `connect`, gives each text
//! frame to `receive`, sends each frame that the client returns, and calls
//! `closed` when the socket ends. A session keeps its state and the intent of
//! the host (`follow`) across connections; its live subscription and its
//! subscribe in flight are read from the connection. After each input, the
//! client reconciles the two (`reconcile`).

use crate::check::{Broken, Checked};
use crate::connection::{Connection, Decoded, Link, Op, Request, Stop};
use crate::fold::{State, ack};
use crate::follow::Session;
use crate::frame::{self, Reply, ServerFrame, Subscribed};
use crate::handshake::{Credential, Step};
use crate::json::{self, Json, Limits};
use crate::operation::{self, Operation};
use crate::reconcile::subscribe_fits;
use crate::records::{Feed, RecordFrame};
use crate::seq::Seq;
use std::collections::HashMap;
use std::time::Duration;

pub use crate::connection::{MAX_IN_FLIGHT, Refusal};
pub use crate::follow::{Follow, Hold, Wait};

/// The close code of a token that the server refused.
pub const UNAUTHORIZED: u16 = 4401;

/// What the client tells the host.
#[derive(Debug, Clone, PartialEq)]
pub enum Output {
    /// Send this text frame.
    Send(String),
    /// The server took the handshake: requests may go.
    Welcome,
    /// The server speaks another protocol: the client must update.
    Refused(u64),
    /// The reply to a request that the host made with `request`.
    Reply {
        id: String,
        result: Result<Reply, (String, String)>,
    },
    /// The state of this session changed.
    Changed(String),
    /// The records feed changed: its reply, a change, or a full list.
    RecordsChanged,
    /// The records subscription ended without the client's unsubscribe: the
    /// rows stay, and the host subscribes again.
    RecordsEnded,
    /// The session ended; its state stays, and no subscribe for it goes on
    /// this connection until the host states its intent again or a `history`
    /// reply says that the instance that ended was replaced (`Follow::Held`).
    Ended { session: String, crashed: bool },
    /// The server answered a request that reconciles the intent of the
    /// host for `session` (`op` is `subscribe` or `unsubscribe`) with this
    /// error, an answer to the last statement of the host. The intent stays
    /// as the host stated it; `Client::subscribed` gives whether a
    /// subscription lives. The client sends no request for the session on
    /// this connection until the host states it again (`Follow::Held`).
    Failed {
        session: String,
        op: &'static str,
        code: String,
        text: String,
    },
}

/// What the host does after a close.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Next {
    /// Open a new connection: it subscribes again with `after`.
    Reconnect,
    /// Stop: no connection of the client took the handshake yet, or the
    /// connection ended by a break or a refusal. Reconnecting would meet the
    /// same end.
    Stop,
}

/// The end of a connection, from `Client::closed`.
#[derive(Debug, Clone, PartialEq)]
pub struct Closed {
    /// What the host does next.
    pub next: Next,
    /// The host's requests that were in flight when the connection ended, in
    /// send order: the id and the op, the name of a custom one as it went.
    /// Their replies are lost, so their
    /// result is `Unknown` (ADR 0006 §4): the client never sends one of them
    /// again, and the user decides whether to send it again. A subscribe or
    /// an `unsubscribe` that reconciles the host's intent is not one of
    /// them: the next connection states the intent again.
    pub unknown: Vec<(String, String)>,
}

#[derive(Debug)]
pub struct Client {
    limits: Limits,
    pub(crate) sessions: HashMap<String, Session>,
    /// The statements of the host, for all sessions: each takes the next
    /// number, so no two share one, those of a forgotten session neither.
    statements: u64,
    pub(crate) connection: Option<Connection>,
    /// The records feed of the user, from its last reply, its changes, and
    /// its full lists. It outlives a connection, as a session state does.
    records: Feed,
    /// A connection of the client took the handshake: a fact of the frames
    /// of the server, which outlives the connection (`closed`).
    welcomed: bool,
    /// Enabled extension names advertised by the current connection's `welcome`.
    extensions: Vec<String>,
}

impl Client {
    /// A client with the decode bounds of the wire.
    pub fn new() -> Client {
        Client::with_limits(json::WIRE)
    }

    /// A client with other decode bounds, for tests.
    pub fn with_limits(limits: Limits) -> Client {
        Client {
            limits,
            sessions: HashMap::new(),
            statements: 0,
            connection: None,
            records: Feed::default(),
            welcomed: false,
            extensions: Vec::new(),
        }
    }

    /// Enabled extension names advertised by the server in `welcome.extensions`.
    pub fn extensions(&self) -> &[String] {
        &self.extensions
    }

    /// Whether the server advertised `name` in `welcome.extensions`.
    pub fn has_extension(&self, name: &str) -> bool {
        self.extensions.iter().any(|ext| ext == name)
    }

    /// The records feed of the user, from its reply and its changes
    /// (`docs/features/live-records.md`). The host sends
    /// `Operation::records_subscribe()` after a welcome, and
    /// `Operation::records_unsubscribe()` to end it.
    pub fn records(&self) -> &Feed {
        &self.records
    }

    /// The state of `session`, when the client has followed it.
    pub fn state(&self, session: &str) -> Option<&State> {
        self.sessions.get(session).map(|s| &s.state)
    }

    /// Drops the state of `session` when the client does not follow it and
    /// has no subscription or subscribe of it on the way. Gives whether it
    /// dropped one.
    pub fn forget(&mut self, session: &str) -> bool {
        let idle =
            self.sessions.get(session).is_some_and(|s| !s.wanted()) && !self.attached(session);
        if idle {
            self.sessions.remove(session);
            if let Some(c) = self.connection.as_mut() {
                c.forget(session);
            }
        }
        idle
    }

    /// Starts a new connection: the host has opened the socket and gives the
    /// credential of this connection.
    pub fn connect(&mut self, credential: Credential) {
        self.extensions.clear();
        self.connection = Some(Connection::new(credential));
    }

    /// The socket ended, with its close code or none for a lost connection,
    /// or the host could not open one (a failed connect or upgrade). Once a
    /// connection of the client took the handshake, any end reconnects,
    /// `4408` (the slow end) and a failed open too, but a break, a refusal,
    /// and `4401`: the server refused the token, and the next connection
    /// would send the same one. Before it, every end stops, as the first
    /// connect of the TUI does (`docs/features/tui-attach.md`, decision 10).
    /// The host's
    /// requests that were in flight lose their replies: they come back in
    /// `unknown`, and none of them goes again (ADR 0006 §4).
    pub fn closed(&mut self, code: Option<u16>) -> Closed {
        self.extensions.clear();
        let connection = self.connection.take();
        let ended = connection
            .as_ref()
            .is_some_and(|c| matches!(c.link, Link::Ended));
        let unknown = connection.as_ref().map_or_else(Vec::new, |c| {
            (host_requests(c).into_iter())
                .map(|(id, request)| (id.clone(), request.op.name().to_owned()))
                .collect()
        });
        let next = match self.welcomed && !ended && code != Some(UNAUTHORIZED) {
            true => Next::Reconnect,
            false => Next::Stop,
        };
        Closed { next, unknown }
    }

    /// The host follows `session`: the frames that reconcile it, a
    /// subscribe with `after` when the client holds a state of it. With no
    /// room now (before a welcome, while 16 requests wait, or while its old
    /// subscription ends), the subscribe goes at a later input. At most 16
    /// sessions are followed, the subscriptions of one connection.
    pub fn subscribe(&mut self, session: &str) -> Result<Vec<String>, Refusal> {
        let wanted = self.sessions.get(session).is_some_and(Session::wanted);
        if !wanted && self.sessions.values().filter(|s| s.wanted()).count() >= MAX_IN_FLIGHT {
            return Err(Refusal::TooManySubscriptions);
        }
        if !subscribe_fits(session) {
            return Err(Refusal::TooLarge);
        }
        self.statements += 1;
        let s = self.sessions.entry(session.to_owned()).or_default();
        s.state_intent(true, self.statements);
        Ok(self.pump())
    }

    /// The host stops following `session`: the frames that reconcile it, an
    /// `unsubscribe` of its live subscription, at once or when its subscribe
    /// in flight has its reply.
    pub fn unsubscribe(&mut self, session: &str) -> Vec<String> {
        match self.sessions.get_mut(session) {
            Some(s) => {
                self.statements += 1;
                s.state_intent(false, self.statements);
                self.pump()
            }
            None => vec![],
        }
    }

    /// Whether a subscription of `session` lives on the connection.
    pub fn subscribed(&self, session: &str) -> bool {
        self.live_sub(session).is_some()
    }

    /// The state of the following of `session`, when the client holds it,
    /// derived from the intent of the host and the frames of the server: for
    /// a followed session, why no subscription of it lives.
    pub fn follow(&self, session: &str) -> Option<Follow> {
        let s = self.sessions.get(session)?;
        if !s.wanted() {
            return Some(Follow::Unwanted);
        }
        let Some(c) = self.connection.as_ref().filter(|c| c.ready()) else {
            return Some(Follow::Waiting(Wait::Connection));
        };
        Some(if let Some(hold) = c.hold(session, s.stated()) {
            Follow::Held(hold)
        } else if c.in_flight(session, &["unsubscribe"]) {
            Follow::Waiting(Wait::Ending)
        } else if c.live_sub(session).is_some() {
            Follow::Live
        } else if c.in_flight(session, &["subscribe"]) {
            Follow::Subscribing
        } else if c.subscriptions() >= MAX_IN_FLIGHT {
            // `forget` keeps the state of a session with a live sub or a
            // subscribe in flight: each place is of a session that it keeps.
            let subscribing = (c.requests.values())
                .filter(|r| r.op.known() == Some("subscribe"))
                .filter_map(|r| r.session.as_ref());
            let mut unwanted: Vec<String> = (c.subs.values().chain(subscribing))
                .filter(|id| !self.sessions[*id].wanted())
                .cloned()
                .collect();
            unwanted.sort();
            Follow::Waiting(Wait::Places { unwanted })
        } else {
            Follow::Waiting(Wait::Requests)
        })
    }

    /// A request of `op` with `params`: its id and its frames. Use
    /// `subscribe` and `unsubscribe` for a subscription.
    pub fn request(
        &mut self,
        op: &'static str,
        params: Json,
    ) -> Result<(String, Vec<String>), Refusal> {
        if matches!(op, "subscribe" | "unsubscribe") {
            return Err(Refusal::Subscription);
        }
        let session = params
            .get("session")
            .and_then(Json::as_str)
            .map(str::to_owned);
        self.send(Op::Known(op), params, session, None, None)
    }

    /// Sends an `operation` that its constructor checked: its id and its
    /// frames. The connection keeps it with the op and the deadline of the
    /// op until its reply, which `receive` matches by id.
    pub fn perform(&mut self, operation: Operation) -> Result<(String, Vec<String>), Refusal> {
        let session = operation.session().map(str::to_owned);
        let op = match operation.known() {
            Some(op) => Op::Known(op),
            None => Op::Custom(operation.name().to_owned()),
        };
        self.send(op, operation.params(), session, None, None)
    }

    /// The host's requests that wait for a reply, in the order of their ids:
    /// the id, the op, and the deadline of the op from its send. A subscribe
    /// or an `unsubscribe` that reconciles the intent of the host is not one
    /// of them.
    pub fn outstanding(&self) -> Vec<(&str, &str, Option<Duration>)> {
        let Some(c) = self.connection.as_ref().filter(|c| c.ready()) else {
            return vec![];
        };
        (host_requests(c).into_iter())
            .map(|(id, request)| (id.as_str(), request.op.name(), request.deadline))
            .collect()
    }

    /// A request of `op`, with the session and the sub that it names and the
    /// statement of the host that it reconciles.
    pub(crate) fn send(
        &mut self,
        op: Op,
        params: Json,
        session: Option<String>,
        sub: Option<String>,
        stated: Option<u64>,
    ) -> Result<(String, Vec<String>), Refusal> {
        let instance = params
            .get("instance_id")
            .and_then(Json::as_str)
            .map(str::to_owned);
        // Custom ops are bounded by the server's max extension deadline (300 s).
        let deadline = op
            .known()
            .map_or(Some(operation::MAX_CUSTOM_DEADLINE), operation::deadline);
        let c = self.connection.as_mut().ok_or(Refusal::NotReady)?;
        c.request(
            params,
            Request {
                op,
                session,
                sub,
                stated,
                instance,
                deadline,
            },
        )
    }

    /// Expires an unanswered custom request by wire id, freeing its in-flight
    /// slot and remembering the id so any late reply is ignored cleanly.
    pub fn expire_custom(&mut self, id: &str) -> bool {
        self.connection
            .as_mut()
            .is_some_and(|c| c.expire_custom(id))
    }

    fn live_sub(&self, session: &str) -> Option<String> {
        self.connection.as_ref()?.live_sub(session)
    }

    fn attached(&self, session: &str) -> bool {
        self.connection
            .as_ref()
            .is_some_and(|c| c.attached(session))
    }

    /// Takes one text frame of the server. A break ends the connection: the
    /// host closes it, and `closed` gives `Stop`.
    pub fn receive(&mut self, text: &str) -> Checked<Vec<Output>> {
        let result = self.take(text);
        match (result, self.connection.as_mut()) {
            (Err(broken), Some(c)) => {
                c.link = Link::Ended;
                Err(broken)
            }
            (Err(broken), None) => Err(broken),
            (Ok(mut outputs), _) => {
                outputs.extend(self.pump().into_iter().map(Output::Send));
                Ok(outputs)
            }
        }
    }

    fn take(&mut self, text: &str) -> Checked<Vec<Output>> {
        let limits = self.limits;
        let c = self
            .connection
            .as_mut()
            .filter(|c| !matches!(c.link, Link::Ended))
            .ok_or(Broken("no connection"))?;
        match c.decode(text, limits)? {
            Decoded::Handshake(value) => self.handshake(&value),
            Decoded::Frame(value) => self.frame(&value),
            Decoded::Pending => Ok(vec![]),
        }
    }

    fn handshake(&mut self, value: &Json) -> Checked<Vec<Output>> {
        let c = self.connection.as_mut().expect("a connection");
        let Link::Handshake(handshake) = &mut c.link else {
            return Err(Broken("handshake"));
        };
        match handshake.step(value)? {
            Step::Send(hello) => Ok(vec![Output::Send(hello.encode())]),
            Step::Refused(n) => {
                c.link = Link::Ended;
                Ok(vec![Output::Refused(n)])
            }
            Step::Welcome(extensions) => {
                c.link = Link::Open;
                self.welcomed = true;
                self.extensions = extensions;
                Ok(vec![Output::Welcome])
            }
        }
    }

    fn frame(&mut self, value: &Json) -> Checked<Vec<Output>> {
        let c = self.connection.as_mut().expect("a connection");
        match frame::parse(value, |id| {
            c.requests
                .get(id)
                .map(|r| r.op.sent())
                .or_else(|| c.has_expired(id).then_some(crate::frame::Sent::Custom("")))
        })? {
            ServerFrame::Res { id, result } => {
                if let Some(request) = c.requests.remove(&id) {
                    self.reply(id, request, result)
                } else {
                    c.forget_expired(&id);
                    Ok(vec![])
                }
            }
            ServerFrame::Event { sub, .. } | ServerFrame::SessionEnd { sub, .. }
                if c.gone.contains(&sub) =>
            {
                Ok(vec![])
            }
            ServerFrame::Event { sub, event } => {
                let session = c
                    .subs
                    .get(&sub)
                    .ok_or(Broken("event of no subscription"))?
                    .clone();
                // `forget` keeps the state of a session with a live sub.
                let state = &mut self
                    .sessions
                    .get_mut(&session)
                    .expect("a subscribed session")
                    .state;
                let from = state.seq;
                state.apply(*event)?;
                let mut outputs = ack_output(&sub, &from, &state.seq);
                outputs.push(Output::Changed(session));
                Ok(outputs)
            }
            ServerFrame::SessionEnd { sub, crashed } => {
                let session = c
                    .subs
                    .remove(&sub)
                    .ok_or(Broken("end of no subscription"))?;
                let s = &self.sessions[&session];
                // The session stopped: a subscribe would find none, so the
                // end holds the following of this statement of the host,
                // unless a `history` reply says that the instance was
                // replaced (`Connection::hold`).
                // A sub lives only after a subscribe reply, which gives the
                // state its instance.
                let instance = s.state.instance_id.clone().expect("a subscribed state");
                c.stop(session.clone(), Stop::Ended(instance), s.stated());
                Ok(vec![Output::Ended { session, crashed }])
            }
            ServerFrame::Record(frame) => self.record(frame),
            ServerFrame::RecordsEnd => {
                let c = self.connection.as_mut().expect("a connection");
                if !c.records {
                    return Err(Broken("records end"));
                }
                c.records = false;
                self.records.end();
                Ok(vec![Output::RecordsEnded])
            }
        }
    }

    /// A `record` or `records` frame: it is a break before the
    /// `records.subscribe` reply or after the `records.unsubscribe` reply.
    fn record(&mut self, frame: RecordFrame) -> Checked<Vec<Output>> {
        let c = self.connection.as_mut().expect("a connection");
        if !c.records {
            return Err(Broken("record frame"));
        }
        match frame {
            RecordFrame::Change(change) => self.records.applied(change),
            RecordFrame::Full { records, more } => self.records.full(records, more),
        }
        Ok(vec![Output::RecordsChanged])
    }

    fn reply(
        &mut self,
        id: String,
        request: Request,
        result: Result<Reply, (String, String)>,
    ) -> Checked<Vec<Output>> {
        let c = self.connection.as_mut().expect("a connection");
        // A custom op matches no arm but the last: the client keeps no state
        // for it, whatever its name.
        match (request.op.known(), request.session, result) {
            (Some("subscribe"), Some(session), Ok(Reply::Subscribe { sub, subscribed })) => {
                // A sub id is unique on the connection, a gone one too.
                if c.subs.contains_key(&sub) || c.gone.contains(&sub) {
                    return Err(Broken("subscribe sub"));
                }
                // `forget` keeps the state of a session with a subscribe on the way.
                let s = self
                    .sessions
                    .get_mut(&session)
                    .expect("a session with a subscribe");
                // The reply is the last answer of the server for the session:
                // it serves it. A replaced instance stays replaced: an instance
                // that the server replaced never serves again.
                c.answers.remove(&session);
                let snapshot = matches!(subscribed, Subscribed::Snapshot(_));
                let from = s.state.seq;
                s.state.subscribed(subscribed)?;
                // A snapshot is the credit base of the server: no ack for it.
                let from = if snapshot { s.state.seq } else { from };
                let mut outputs = ack_output(&sub, &from, &s.state.seq);
                c.subs.insert(sub, session.clone());
                outputs.push(Output::Changed(session));
                Ok(outputs)
            }
            (Some("subscribe"), Some(session), Err(error)) => {
                let stated = request.stated.expect("a subscribe names its statement");
                Ok(self.refused(session, "subscribe", error, stated))
            }
            // `reconcile::Client::unsubscribed`.
            (Some("unsubscribe"), session, result) => {
                let sub = request.sub.expect("an unsubscribe names its sub");
                let session = session.expect("an unsubscribe names its session");
                let stated = request.stated.expect("an unsubscribe names its statement");
                Ok(self.unsubscribed(session, sub, stated, result))
            }
            // The records feed: its reply replaces the list, and the
            // unsubscribe ends it on the connection.
            (Some("records.subscribe"), _, Ok(Reply::Records { records, more })) => {
                c.records = true;
                self.records = Feed::subscribed(records, more);
                Ok(vec![Output::RecordsChanged])
            }
            (Some("records.unsubscribe"), _, result) => {
                // A refusal such as `busy` leaves the server subscription
                // live, so its frames still apply; only an ok reply ends it.
                if result.is_ok() {
                    c.records = false;
                }
                Ok(vec![Output::Reply { id, result }])
            }
            // The session started again: the instance that the page named
            // was replaced, so an end of it holds no more.
            // Only a page of the instance of the state is recorded: a page of
            // an older instance says nothing of the current one.
            (Some("history"), Some(session), Err((code, text))) if code == "instance_changed" => {
                let current = |i: &String| {
                    let s = self.sessions.get(&session);
                    s.and_then(|s| s.state.instance_id.as_ref()) == Some(i)
                };
                if let Some(instance) = request.instance.filter(current) {
                    c.replaced.insert(session, instance);
                }
                Ok(vec![Output::Reply {
                    id,
                    result: Err((code, text)),
                }])
            }
            (_, _, result) => Ok(vec![Output::Reply { id, result }]),
        }
    }
}

impl Default for Client {
    fn default() -> Client {
        Client::new()
    }
}

/// The host's requests of `c`, the ones that reconcile no statement, in the
/// order of their ids: the ids of one connection count from 0 in decimal, so
/// a shorter id is an older one.
fn host_requests(c: &Connection) -> Vec<(&String, &Request)> {
    let mut requests: Vec<_> = (c.requests.iter())
        .filter(|(_, request)| request.stated.is_none())
        .collect();
    requests.sort_by_key(|(id, _)| (id.len(), id.as_str()));
    requests
}

fn ack_output(sub: &str, from: &Seq, to: &Seq) -> Vec<Output> {
    ack(sub, from, to)
        .map(|frame| Output::Send(frame.encode()))
        .into_iter()
        .collect()
}
