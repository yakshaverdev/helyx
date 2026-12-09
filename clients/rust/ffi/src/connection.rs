//! The object that the bindings expose: the network thread of one server, the
//! operations that the desktop app sends, and the callback that the host
//! implements (`docs/features/client-kit.md`, "Bindings for Swift" and "A
//! remote server").

use crate::blocks;
use crate::convert;
use crate::types::{AskAnswer, NetError, Snapshot};
use helyx_client_core::link::Link;
use helyx_client_core::operation::{Invalid, Operation};
use helyx_client_net::{self, Command, Server, Shared, State, Store};
use std::net::IpAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::JoinHandle;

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
            helyx_client_net::became_active(&sender);
        }
        let thread = self
            .thread
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(thread) = thread {
            // A host that releases the last handle of the connection in
            // `on_snapshot` drops it on the thread of the network layer: a
            // join of that thread would wait for itself.
            if thread.thread().id() != std::thread::current().id() {
                let _ = thread.join();
            }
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

fn parse_state(bytes: Vec<u8>) -> Result<State, String> {
    let text = String::from_utf8(bytes).map_err(|_| "the state is not valid".to_owned())?;
    State::from_bytes(&text).ok_or_else(|| "the state is not valid".to_owned())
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
    let thread_shared = shared.clone();
    // The callback runs on the network thread, so the host hears about a
    // change without a poll of its own.
    let notify = move || {
        let snapshot = {
            let mut shared = thread_shared.lock().unwrap_or_else(PoisonError::into_inner);
            convert::snapshot(&mut shared)
        };
        let _ = listener.on_snapshot(snapshot);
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
        next_send: AtomicU64::new(1),
    })
}
