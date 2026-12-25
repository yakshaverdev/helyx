//! The guards of one socket of the network layer (`docs/features/
//! client-kit.md`, "The network layer"): the waits, the watchdog that holds
//! the deadlines of the socket, and the plain/TLS transport stream.

use std::io::{Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

/// The waits of a connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Waits {
    /// The TCP connect.
    pub connect: Duration,
    /// The upgrade and the wait for `welcome`, in all: the auth wait of the
    /// server (`docs/features/wire-protocol.md`, "Bounds").
    pub welcome: Duration,
    /// A server that is gone: no inbound bytes or frame for this long after the
    /// welcome. The server pings every 15,000 ms and ends a silent client
    /// at 45,000 ms; the app does the same.
    pub silence: Duration,
    /// Each batch of frames that the app sends.
    pub send: Duration,
    /// The pause before a reconnect.
    pub pause: Duration,
    /// How often the thread takes the commands of the window, and the
    /// watchdog checks its deadlines.
    pub poll: Duration,
    /// How long an unanswered custom op stays in flight before its slot is
    /// recovered and its send fails with a timeout (300 s server max extension
    /// deadline + 15 s margin).
    pub custom_timeout: Duration,
    /// The send buffer of the socket, when a test needs a batch of sends to
    /// outlast its deadline: the batch cannot fit in the buffers of the OS,
    /// whatever their size. None leaves the buffer of the OS. Only a build
    /// with the feature `stub` holds this field.
    #[cfg(feature = "stub")]
    pub send_buffer: Option<usize>,
}

/// The waits of the app.
pub const WAITS: Waits = Waits {
    connect: Duration::from_millis(5_000),
    welcome: Duration::from_millis(5_000),
    silence: Duration::from_millis(45_000),
    send: Duration::from_millis(5_000),
    pause: Duration::from_millis(1_000),
    poll: Duration::from_millis(100),
    custom_timeout: Duration::from_secs(315),
    #[cfg(feature = "stub")]
    send_buffer: None,
};

/// No deadline.
const NONE: u64 = u64::MAX;

/// The watchdogs whose thread runs, for the test of their end.
static LIVE: AtomicUsize = AtomicUsize::new(0);

/// The watchdogs whose thread runs.
#[doc(hidden)]
pub fn live_watchdogs() -> usize {
    LIVE.load(Ordering::SeqCst)
}

/// The deadlines of one socket, as instants in milliseconds from its start:
/// the read deadline (fixed during handshake; extended on inbound read progress
/// after welcome), and the deadline of a batch of sends. A thread checks them
/// every `poll` and shuts the socket down when one has passed, whatever read or
/// write is in progress; it ends then, or within `poll` of the drop of the
/// `Watchdog`. It sends no close frame: a write of the app can be in progress
/// on the socket, and a frame in its middle would break the stream.
pub(crate) struct Watchdog {
    start: Instant,
    read_at: Arc<AtomicU64>,
    send_at: Arc<AtomicU64>,
    welcomed: Arc<AtomicBool>,
    fired: Arc<AtomicBool>,
    done: Arc<AtomicBool>,
}

/// Shared read-progress handle that extends the post-welcome silence deadline
/// whenever inbound bytes arrive, so large frames over slow links do not hit
/// false silence timeouts while trickle bytes during handshake still cannot
/// extend the welcome wait.
pub(crate) struct ReadProgress {
    start: Instant,
    read_at: Arc<AtomicU64>,
    welcomed: Arc<AtomicBool>,
    silence: Duration,
}

impl ReadProgress {
    fn touch(&self) {
        if self.welcomed.load(Ordering::Relaxed) {
            let at = (self.start.elapsed() + self.silence).as_millis() as u64;
            self.read_at.store(at, Ordering::SeqCst);
        }
    }
}

impl Watchdog {
    /// A watchdog of `stream` whose read deadline is `wait` from now.
    pub fn start(stream: &TcpStream, wait: Duration, poll: Duration) -> std::io::Result<Watchdog> {
        let watched = stream.try_clone()?;
        let start = Instant::now();
        let read_at = Arc::new(AtomicU64::new(wait.as_millis() as u64));
        let send_at = Arc::new(AtomicU64::new(NONE));
        let welcomed = Arc::new(AtomicBool::new(false));
        let fired = Arc::new(AtomicBool::new(false));
        let done = Arc::new(AtomicBool::new(false));
        let (r, s, f, d) = (
            read_at.clone(),
            send_at.clone(),
            fired.clone(),
            done.clone(),
        );
        LIVE.fetch_add(1, Ordering::SeqCst);
        std::thread::spawn(move || {
            while !d.load(Ordering::SeqCst) {
                let now = start.elapsed().as_millis() as u64;
                if now > r.load(Ordering::SeqCst) || now > s.load(Ordering::SeqCst) {
                    f.store(true, Ordering::SeqCst);
                    let _ = watched.shutdown(Shutdown::Both);
                    break;
                }
                std::thread::sleep(poll);
            }
            LIVE.fetch_sub(1, Ordering::SeqCst);
        });
        Ok(Watchdog {
            start,
            read_at,
            send_at,
            welcomed,
            fired,
            done,
        })
    }

    pub fn progress(&self, silence: Duration) -> ReadProgress {
        ReadProgress {
            start: self.start,
            read_at: self.read_at.clone(),
            welcomed: self.welcomed.clone(),
            silence,
        }
    }

    pub fn mark_welcomed(&self, silence: Duration) {
        self.welcomed.store(true, Ordering::SeqCst);
        self.heard(silence);
    }

    fn at(&self, wait: Duration) -> u64 {
        (self.start.elapsed() + wait).as_millis() as u64
    }

    /// A message was read: the read deadline is `wait` from now.
    pub fn heard(&self, wait: Duration) {
        self.read_at.store(self.at(wait), Ordering::SeqCst);
    }

    /// A batch of sends starts, to end within `wait`.
    pub fn sending(&self, wait: Duration) {
        self.send_at.store(self.at(wait), Ordering::SeqCst);
    }

    /// The batch of sends ended.
    pub fn sent(&self) {
        self.send_at.store(NONE, Ordering::SeqCst);
    }

    /// The watchdog shut the socket down.
    pub fn fired(&self) -> bool {
        self.fired.load(Ordering::SeqCst)
    }
}

impl Drop for Watchdog {
    fn drop(&mut self) {
        self.done.store(true, Ordering::SeqCst);
    }
}

/// The stream under the WebSocket: the plain socket of a local server, or the
/// TLS stream of a remote one, paired with its watchdog read-progress handle.
pub(crate) struct Transport {
    stream: Stream,
    progress: ReadProgress,
}

enum Stream {
    Plain(TcpStream),
    Tls(Box<rustls::StreamOwned<rustls::ClientConnection, TcpStream>>),
}

impl Transport {
    pub fn plain(stream: TcpStream, progress: ReadProgress) -> Self {
        Self {
            stream: Stream::Plain(stream),
            progress,
        }
    }

    pub fn tls(
        stream: rustls::StreamOwned<rustls::ClientConnection, TcpStream>,
        progress: ReadProgress,
    ) -> Self {
        Self {
            stream: Stream::Tls(Box::new(stream)),
            progress,
        }
    }

    pub fn set_nonblocking(&self, nonblocking: bool) -> std::io::Result<()> {
        match &self.stream {
            Stream::Plain(stream) => stream.set_nonblocking(nonblocking),
            Stream::Tls(stream) => stream.sock.set_nonblocking(nonblocking),
        }
    }
}

impl Read for Transport {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = match &mut self.stream {
            Stream::Plain(stream) => stream.read(buf)?,
            Stream::Tls(stream) => stream.read(buf)?,
        };
        if n > 0 {
            self.progress.touch();
        }
        Ok(n)
    }
}

impl Write for Transport {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match &mut self.stream {
            Stream::Plain(stream) => stream.write(buf),
            Stream::Tls(stream) => stream.write(buf),
        }
    }

    fn flush(&mut self) -> std::io::Result<()> {
        match &mut self.stream {
            Stream::Plain(stream) => stream.flush(),
            Stream::Tls(stream) => stream.flush(),
        }
    }
}
