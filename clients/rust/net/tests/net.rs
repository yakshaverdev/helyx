//! The network thread against a stub server on the loopback: the handshake
//! with the proof of the token, the records feed and the live list of a
//! server with no Hub, a follow, the `4408` slow close, the reconnect with
//! `after`, the waits before the welcome, and the breaks of the wire contract.

use helyx_client_core::client::{Follow, Hold, Wait};
use helyx_client_core::frame::Reply;
use helyx_client_core::json::SERVER_FRAME_BYTES;
use helyx_client_core::json::{Json, decode};
use helyx_client_core::operation::{NewWorktree, Operation};
use helyx_client_core::records::Status;
use helyx_client_net as net;
use net::send::SendOutcome;
use net::socket::{WAITS, Waits};
use net::stub::{self, LIVE, challenge, next_text, welcome};
use net::{Command, RequestState, Server, Shared};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tungstenite::protocol::CloseFrame;
use tungstenite::protocol::frame::coding::CloseCode;
use tungstenite::{Message, WebSocket, accept};

const TOKEN: &str = "tok-q4";
const LIVE_SESSIONS: &str = r#"{"sessions":[{"id":"s1","instance_id":"i1","cwd":"/r","model":"fake/echo","status":"idle"}]}"#;
const FRAME_WAIT: Duration = Duration::from_secs(5);
const QUIET_MARGIN: Duration = Duration::from_millis(500);
const LOAD_MARGIN: Duration = Duration::from_secs(10);
const SHORT_MARGIN: Duration = Duration::from_secs(3);

type DynamicState = Arc<Mutex<Result<Server, String>>>;

fn pause_waits(pause: Duration) -> Waits {
    Waits { pause, ..WAITS }
}

fn server_with(port: u16, token: &str) -> Server {
    Server::local("127.0.0.1".parse().unwrap(), port, token)
}

#[track_caller]
fn bind() -> (TcpListener, u16) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    (listener, port)
}

#[track_caller]
fn accept_ws(listener: &TcpListener) -> WebSocket<TcpStream> {
    listener.set_nonblocking(true).unwrap();
    let deadline = Instant::now() + LOAD_MARGIN;
    let stream = loop {
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    panic!("timed out waiting for client connection");
                }
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(e) => panic!("accept failed: {e}"),
        }
    };
    let _ = listener.set_nonblocking(false);
    stream.set_nonblocking(false).unwrap();
    stream.set_read_timeout(Some(FRAME_WAIT)).unwrap();
    let mut ws = accept(stream).unwrap();
    ws.get_mut().set_read_timeout(Some(FRAME_WAIT)).unwrap();
    ws
}

/// Drives the network thread and cleans up socket/thread resources on drop.
struct Harness {
    shared: Arc<Mutex<Shared>>,
    commands: Option<Sender<Command>>,
    lines: Receiver<String>,
    thread: Option<JoinHandle<String>>,
    listener: Option<TcpListener>,
    port: u16,
}

impl Harness {
    fn spawn_inner<F>(
        source: F,
        waits: Waits,
        listener: Option<TcpListener>,
        port: u16,
        init: impl FnOnce(&Sender<Command>),
    ) -> Harness
    where
        F: Fn() -> Result<Server, String> + Send + Sync + 'static,
    {
        let shared = Arc::new(Mutex::new(Shared::new()));
        let (commands, receive) = channel();
        init(&commands);
        let (lines_tx, lines) = channel();
        let thread_shared = shared.clone();
        let thread = std::thread::spawn(move || {
            let read = thread_shared.clone();
            let notify = move || {
                let _ = lines_tx.send(read.lock().unwrap().line.clone());
            };
            net::run_with(&source, None, &thread_shared, &receive, &notify, waits)
        });
        Harness {
            shared,
            commands: Some(commands),
            lines,
            thread: Some(thread),
            listener,
            port,
        }
    }

    fn spawn<F>(source: F, waits: Waits) -> Harness
    where
        F: Fn() -> Result<Server, String> + Send + Sync + 'static,
    {
        Harness::spawn_inner(source, waits, None, 0, |_| {})
    }

    fn dynamic_with(
        init: Result<Server, String>,
        waits: Waits,
        init_cmds: impl FnOnce(&Sender<Command>),
    ) -> (Harness, DynamicState) {
        let state = Arc::new(Mutex::new(init));
        let source_state = state.clone();
        (
            Harness::spawn_inner(
                move || source_state.lock().unwrap().clone(),
                waits,
                None,
                0,
                init_cmds,
            ),
            state,
        )
    }

    fn dynamic(init: Result<Server, String>, waits: Waits) -> (Harness, DynamicState) {
        Harness::dynamic_with(init, waits, |_| {})
    }

    #[track_caller]
    fn listen_with(token: &str, waits: Waits, init: impl FnOnce(&Sender<Command>)) -> Harness {
        let (listener, port) = bind();
        let server = server_with(port, token);
        Harness::spawn_inner(stub::fixed(&server), waits, Some(listener), port, init)
    }

    #[track_caller]
    fn listen(token: &str, waits: Waits) -> Harness {
        Harness::listen_with(token, waits, |_| {})
    }

    #[track_caller]
    fn welcomed(waits: Waits) -> (Harness, WebSocket<TcpStream>) {
        let h = Harness::listen(TOKEN, waits);
        let mut ws = h.accept();
        welcome(&mut ws, TOKEN);
        (h, ws)
    }

    #[track_caller]
    fn started(waits: Waits) -> (Harness, WebSocket<TcpStream>) {
        let h = Harness::listen(TOKEN, waits);
        let mut ws = h.accept();
        start_no_hub(&mut ws, TOKEN);
        (h, ws)
    }

    #[track_caller]
    fn accept(&self) -> WebSocket<TcpStream> {
        accept_ws(self.listener.as_ref().expect("listener dropped"))
    }

    fn drop_listener(&mut self) {
        self.listener.take();
    }

    #[track_caller]
    fn rebind(&mut self) {
        self.listener = Some(TcpListener::bind(("127.0.0.1", self.port)).unwrap());
    }

    #[track_caller]
    fn send(&self, cmd: Command) {
        self.commands
            .as_ref()
            .expect("commands dropped")
            .send(cmd)
            .unwrap();
    }

    #[track_caller]
    fn send_op(&self, send: Option<u64>, operation: Operation) {
        self.send(Command::Operation { send, operation });
    }

    #[track_caller]
    fn became_active(&self) {
        net::became_active(self.commands.as_ref().expect("commands dropped"));
    }

    #[track_caller]
    fn until(&self, done: impl Fn(&Shared) -> bool) {
        let deadline = Instant::now() + LOAD_MARGIN;
        while !done(&self.shared.lock().unwrap()) {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                panic!("timed out waiting for shared state");
            }
            match self.lines.recv_timeout(left) {
                Ok(_) => {}
                Err(e) => panic!("timed out waiting for shared state: {e}"),
            }
        }
    }

    #[track_caller]
    fn wait_lines(&self, mut count: usize, label: &str, pred: impl Fn(&str) -> bool) {
        let deadline = Instant::now() + LOAD_MARGIN;
        while count > 0 {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                panic!("timed out waiting for {label}");
            }
            let line = match self.lines.recv_timeout(left) {
                Ok(line) => line,
                Err(e) => panic!("timed out waiting for {label}: {e}"),
            };
            if pred(&line) {
                count -= 1;
            }
        }
    }

    #[track_caller]
    fn wait_line(&self, want: &str) {
        self.wait_lines(1, want, |line| line == want);
    }

    fn is_finished(&self) -> bool {
        self.thread.as_ref().is_some_and(JoinHandle::is_finished)
    }

    #[track_caller]
    fn lock(&self) -> MutexGuard<'_, Shared> {
        self.shared.lock().unwrap()
    }

    fn drop_commands(&mut self) {
        self.commands.take();
    }

    /// Joins without dropping `commands`, asserting the thread stops on its own.
    #[track_caller]
    fn join_alive(&mut self) -> String {
        self.thread.take().expect("thread joined").join().unwrap()
    }

    #[track_caller]
    fn join(&mut self) -> String {
        self.drop_commands();
        self.join_alive()
    }

    #[track_caller]
    fn disconnect_and_join(&mut self, ws: WebSocket<TcpStream>) -> String {
        self.drop_commands();
        drop(ws);
        self.drop_listener();
        self.join_alive()
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        if let Some(commands) = self.commands.take() {
            net::stop(&commands);
        }
        self.listener.take();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn run_once(port: u16) -> String {
    let shared = Mutex::new(Shared::new());
    let (_commands, receive) = channel();
    net::run(
        &stub::fixed(&stub::local(port)),
        None,
        &shared,
        &receive,
        &|| {},
    )
}

#[track_caller]
fn against_state(serve: impl FnOnce(WebSocket<TcpStream>) + Send + 'static) -> (String, Shared) {
    let (server, stub) = stub::one(serve);
    let shared = Mutex::new(Shared::new());
    let receive = channel::<Command>().1;
    let line = net::run(&stub::fixed(&server), None, &shared, &receive, &|| {});
    stub.join().unwrap();
    (line, shared.into_inner().unwrap())
}

#[track_caller]
fn against(serve: impl FnOnce(WebSocket<TcpStream>) + Send + 'static) -> String {
    against_state(serve).0
}

#[track_caller]
fn json(s: &str) -> Json {
    decode(s).unwrap()
}

fn op_of(frame: &Json) -> Option<&str> {
    frame.get("op").and_then(Json::as_str)
}

#[track_caller]
fn id_of(frame: &Json) -> &str {
    frame.get("id").and_then(Json::as_str).unwrap()
}

#[track_caller]
fn assert_params(frame: &Json, expected: &str) {
    assert_eq!(frame.get("params"), Some(&json(expected)));
}

#[track_caller]
fn send_text(ws: &mut WebSocket<TcpStream>, text: impl Into<String>) {
    ws.send(Message::text(text.into())).unwrap();
}

#[track_caller]
fn next_request(ws: &mut WebSocket<TcpStream>) -> Json {
    loop {
        let value = json(&next_text(ws));
        if value.get("type").and_then(Json::as_str) == Some("req") {
            return value;
        }
    }
}

#[track_caller]
fn request(ws: &mut WebSocket<TcpStream>, op: &str) -> Json {
    loop {
        let value = next_request(ws);
        if op_of(&value) == Some(op) {
            return value;
        }
    }
}

#[track_caller]
fn ok(ws: &mut WebSocket<TcpStream>, id: &str, result: &str) {
    send_text(
        ws,
        format!(r#"{{"type":"res","id":"{id}","ok":true,"result":{result}}}"#),
    );
}

#[track_caller]
fn ok_req(ws: &mut WebSocket<TcpStream>, frame: &Json, result: &str) {
    ok(ws, id_of(frame), result);
}

#[track_caller]
fn err_req(ws: &mut WebSocket<TcpStream>, frame: &Json, code: &str) {
    let id = id_of(frame);
    send_text(
        ws,
        format!(
            r#"{{"type":"res","id":"{id}","ok":false,"error":{{"code":"{code}","text":"x"}}}}"#
        ),
    );
}

fn close_clean(ws: &mut WebSocket<TcpStream>) {
    let _ = ws.close(None);
    let _ = ws.flush();
}

#[track_caller]
fn close_with(ws: &mut WebSocket<TcpStream>, code: u16, reason: &str) {
    ws.close(Some(CloseFrame {
        code: CloseCode::from(code),
        reason: reason.into(),
    }))
    .unwrap();
    let _ = ws.flush();
}

#[track_caller]
fn subscribe_ok(ws: &mut WebSocket<TcpStream>, frame: &Json, seq: u64) {
    let snap = format!(
        r#"{{"older":0,"instance_id":"i1","seq":{seq},"messages":[{{"id":"u1","role":"user","content":[{{"type":"text","text":"hi"}}]}}],"turn":null,"model":"fake/echo","persisting":true,"context":null,"asks":[],"ui_blocks":[],"activated":[],"queue":{{"steers":0,"follow_ups":0,"running":0,"held":0,"waiting":0}},"usage":{{"input":0,"output":0,"cache_read":0,"cache_write":0,"cost":null,"unknown":false,"list":false}}}}"#
    );
    ok_req(ws, frame, &format!(r#"{{"sub":"0","snapshot":{snap}}}"#));
}

fn after_param(session: &str, seq: u64) -> String {
    format!(
        r#""params":{{"session":"{session}","after":{{"instance_id":"i1","seq":{seq}}},"answers":true}}"#
    )
}

fn session_seq(shared: &Shared, session: &str) -> Option<u64> {
    shared.client.state(session).and_then(|s| s.seq.to_u64())
}

#[track_caller]
fn no_hub(ws: &mut WebSocket<TcpStream>, token: &str) -> (Json, Json) {
    welcome(ws, token);
    let records = request(ws, "records.subscribe");
    err_req(ws, &records, "unknown_op");
    (request(ws, "sessions.saved"), request(ws, "sessions.live"))
}

#[track_caller]
fn start_no_hub(ws: &mut WebSocket<TcpStream>, token: &str) {
    let (saved, live) = no_hub(ws, token);
    ok_req(ws, &live, r#"{"sessions":[]}"#);
    ok_req(ws, &saved, r#"{"items":[],"next":null}"#);
}

#[track_caller]
fn reconnect_no_hub(ws: &mut WebSocket<TcpStream>, token: &str) {
    welcome(ws, token);
    let records = next_request(ws);
    assert_eq!(op_of(&records), Some("records.subscribe"));
    err_req(ws, &records, "unknown_op");
    let live = next_request(ws);
    assert_eq!(op_of(&live), Some("sessions.live"));
    ok_req(ws, &live, r#"{"sessions":[]}"#);
}

fn record(session: &str, title: &str, prompt: &str, status: &str, active_at: u64) -> String {
    format!(
        r#"{{"session":"{session}","owner":{{"id":"u1","name":"ada"}},"project":null,"title":"{title}","labels":[],"visibility":"private","archived":false,"created_at":1,"updated_at":1,"cwd":"/r/{session}","model":"fake/echo","prompt":"{prompt}","active_at":{active_at},"parent":null,"status":"{status}","pinned":false,"snoozed_until":null,"settled_at":null,"archived_at":null,"last_read_seq":0,"inbox":"active","unread":false}}"#
    )
}

fn idle_reply(session: &str, active_at: u64) -> String {
    records_reply(&[record(session, "", "", "idle", active_at)], false)
}

fn records_reply(records: &[String], more: bool) -> String {
    format!(r#"{{"records":[{}],"more":{more}}}"#, records.join(","))
}

fn saved_page(id: &str, prompt: &str, next: Option<&str>) -> String {
    let next = next.map_or_else(|| "null".into(), |c| format!(r#""{c}""#));
    format!(
        r#"{{"items":[{{"id":"{id}","cwd":"/r","model":"m","mtime":0,"prompt":"{prompt}"}}],"next":{next}}}"#
    )
}

fn saved_ids(shared: &Shared) -> Vec<&str> {
    shared.saved.iter().map(|s| s.id.as_str()).collect()
}

fn err_state(code: &str, text: &str) -> RequestState {
    RequestState::Error {
        code: code.into(),
        text: text.into(),
    }
}

fn has_req(shared: &Shared, op: &str, state: &RequestState) -> bool {
    shared
        .requests
        .iter()
        .any(|l| l.op == op && l.state == *state)
}

fn has_failed(shared: &Shared, send: u64, reason: &str) -> bool {
    shared
        .outcomes
        .iter()
        .any(|(id, out)| *id == send && matches!(out, SendOutcome::Failed(r) if r == reason))
}

#[track_caller]
fn custom_reply(send: u64, op: &str, result: &str) -> (Option<u64>, Reply) {
    (
        Some(send),
        Reply::Custom {
            op: op.into(),
            result: json(result),
        },
    )
}

#[track_caller]
fn silent(ws: &mut WebSocket<TcpStream>) -> bool {
    ws.get_mut().set_read_timeout(Some(QUIET_MARGIN)).unwrap();
    let quiet = loop {
        match ws.read() {
            Ok(Message::Text(text)) if text.contains(r#""op":"providers.list""#) => continue,
            read => break matches!(read, Err(tungstenite::Error::Io(_))),
        }
    };
    ws.get_mut().set_read_timeout(Some(FRAME_WAIT)).unwrap();
    quiet
}

#[track_caller]
fn assert_no_records_line(shared: &Shared) {
    assert!(
        shared.requests.iter().all(|l| l.op != "records.subscribe"),
        "records.subscribe should not appear in requests: {:?}",
        shared.requests
    );
}

#[test]
fn token_redaction_and_follow_lines() {
    assert!(!format!("{:?}", Shared::new()).contains("tok-5b1e"));
    assert!(!format!("{:?}", server_with(1, "tok-5b1e")).contains("tok-5b1e"));

    let places = Follow::Waiting(Wait::Places {
        unwanted: vec!["s05".into()],
    });
    let line = net::follow_line("a", &places).unwrap();
    assert!(
        line.contains("16 subscriptions") && line.contains("s05"),
        "{line}"
    );
    assert_eq!(
        net::follow_line("a", &Follow::Waiting(Wait::Places { unwanted: vec![] })).as_deref(),
        Some("a waits for a free place of the 16 subscriptions")
    );
    assert_eq!(
        net::follow_line("a", &Follow::Held(Hold::Ended)).as_deref(),
        Some("a ended")
    );
    assert!(
        net::follow_line("a", &Follow::Waiting(Wait::Requests))
            .unwrap()
            .contains("16 requests")
    );
    for (label, quiet) in [
        ("live", Follow::Live),
        ("subscribing", Follow::Subscribing),
        ("unwanted", Follow::Unwanted),
        ("held refused", Follow::Held(Hold::Refused)),
        ("waiting connection", Follow::Waiting(Wait::Connection)),
        ("waiting ending", Follow::Waiting(Wait::Ending)),
    ] {
        assert_eq!(net::follow_line("a", &quiet), None, "{label}");
    }
}

#[test]
fn wire_contract_breaks_and_refusal() {
    let refused = against(|mut ws| {
        challenge(&mut ws);
        next_text(&mut ws);
        send_text(
            &mut ws,
            r#"{"type":"refused","code":"protocol","server_protocol":13}"#,
        );
        let _ = ws.read();
    });
    assert_eq!(refused, "the server speaks protocol 13: update the app");

    // Pre-welcome frame over the 64 KiB handshake bound breaks immediately before buffering.
    let oversized_handshake = against(|mut ws| {
        let len = (65_536u64 + 1).to_be_bytes();
        let mut header = [0u8; 10];
        header[0] = 0x81;
        header[1] = 0x7f;
        header[2..].copy_from_slice(&len);
        let _ = ws.get_mut().write_all(&header);
        while ws.read().is_ok() {}
    });
    assert_eq!(oversized_handshake, "the server broke the wire contract");

    type SendBad = fn(&mut WebSocket<TcpStream>);
    let breaks: [(&str, SendBad); 3] = [
        ("frame over bound", |ws| {
            let len = (SERVER_FRAME_BYTES as u64 + 1).to_be_bytes();
            let mut header = [0u8; 10];
            header[0] = 0x81;
            header[1] = 0x7f;
            header[2..].copy_from_slice(&len);
            let _ = ws.get_mut().write_all(&header);
        }),
        ("non-utf8 text frame", |ws| {
            let _ = ws.get_mut().write_all(&[0x81, 0x02, 0xff, 0xfe]);
        }),
        ("binary frame", |ws| {
            let _ = ws.send(Message::Binary(vec![b'x'].into()));
        }),
    ];
    for (label, send_bad) in breaks {
        let line = against(move |mut ws| {
            welcome(&mut ws, TOKEN);
            send_bad(&mut ws);
            while ws.read().is_ok() {}
        });
        assert_eq!(line, "the server broke the wire contract", "{label}");
    }

    // Frames coalesced ahead of a binary frame (with or without a leading ping)
    // are processed before the binary frame breaks the connection.
    for (label, ping) in [("without ping", vec![]), ("with ping", vec![0x89, 0x00])] {
        let (line, shared) = against_state(move |mut ws| {
            welcome(&mut ws, TOKEN);
            let records = json(&next_text(&mut ws));
            let refused = format!(
                r#"{{"type":"res","id":"{}","ok":false,"error":{{"code":"unknown_op","text":"x"}}}}"#,
                id_of(&records)
            );
            // Live request takes id 3: records is 0, saved is 1, providers is 2.
            let live = LIVE.replace(r#""id":"0""#, r#""id":"3""#);
            let mut bytes = ping;
            for frame in [refused.as_str(), live.as_str()] {
                bytes.extend([0x81, 126, (frame.len() >> 8) as u8, frame.len() as u8]);
                bytes.extend(frame.as_bytes());
            }
            bytes.extend([0x82, 0x01, b'x']);
            let _ = ws.get_mut().write_all(&bytes);
            while ws.read().is_ok() {}
        });
        assert_eq!(line, "the server broke the wire contract", "{label}");
        assert_eq!(shared.live.len(), 1, "{label}");
    }
}

#[test]
fn pings_do_not_hold_the_welcome_wait_open() {
    let started = Instant::now();
    let line = against(|mut ws| {
        challenge(&mut ws);
        let until = Instant::now() + WAITS.welcome + SHORT_MARGIN;
        while Instant::now() < until {
            if ws.send(Message::Ping(vec![].into())).is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    });
    assert_eq!(line, "the server did not answer in 5000 ms");
    assert!(started.elapsed() >= WAITS.welcome);
}

#[test]
fn a_slow_upgrade_ends_at_its_wait() {
    let (listener, port) = bind();
    let stub = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0u8; 1024];
        let _ = stream.read(&mut buf);
        for byte in b"HTTP/1.1 101 Switching Protocols\r\nX-Slow: aaaaaaaaaaaaaaaaaaaaaaaa" {
            if stream.write_all(std::slice::from_ref(byte)).is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(400));
        }
    });
    let line = run_once(port);
    assert!(line.ends_with("the upgrade took over 5000 ms"), "{line}");
    stub.join().unwrap();
}

#[test]
fn a_slow_frame_does_not_hold_the_welcome_wait_open() {
    let line = against(|mut ws| {
        challenge(&mut ws);
        let _hello = next_text(&mut ws);
        let stream = ws.get_mut();
        if stream.write_all(&[0x81, 0x7e, 0x03, 0xe8]).is_err() {
            return;
        }
        for _ in 0..200 {
            if stream.write_all(b"a").is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    });
    assert_eq!(line, "the server did not answer in 5000 ms");
}

#[test]
fn follow_reconnects_after_slow_close_and_refused_opens() {
    // 4408 slow close: followed session reconnects with `after` seq 5.
    {
        let token = "secret-token";
        let mut h = Harness::listen(token, WAITS);
        let mut ws = h.accept();
        welcome(&mut ws, token);
        let records = request(&mut ws, "records.subscribe");
        assert_eq!(id_of(&records), "0");
        err_req(&mut ws, &records, "unknown_op");
        let live = request(&mut ws, "sessions.live");
        ok_req(&mut ws, &live, LIVE_SESSIONS);
        h.until(|s| !s.live.is_empty());

        h.send(Command::Follow("s1".into()));
        let sub = request(&mut ws, "subscribe");
        assert_params(&sub, r#"{"session":"s1","answers":true}"#);
        subscribe_ok(&mut ws, &sub, 4);
        send_text(
            &mut ws,
            r#"{"type":"event","sub":"0","event":{"type":"notice","session_id":"s1","instance_id":"i1","turn_id":null,"seq":5,"data":{"text":"n"}}}"#,
        );
        close_with(&mut ws, 4408, "slow");

        let mut ws = h.accept();
        welcome(&mut ws, token);
        let records = request(&mut ws, "records.subscribe");
        let subscribe = next_text(&mut ws);
        assert!(
            subscribe.contains(&after_param("s1", 5)),
            "slow close: {subscribe}"
        );
        err_req(&mut ws, &records, "unknown_op");
        let live = next_text(&mut ws);
        assert!(live.contains(r#""op":"sessions.live""#), "{live}");

        assert_eq!(h.disconnect_and_join(ws), "reconnecting");
        let shared = h.lock();
        let state = shared.client.state("s1").unwrap();
        assert_eq!((state.seq.to_u64(), state.notices.len()), (Some(5), 1));
    }

    // Failed opens after a welcome retry until the server returns, then resume with `after`.
    {
        let (mut h, mut ws) = Harness::started(pause_waits(Duration::from_millis(50)));
        h.send(Command::Follow("s1".into()));
        let sub = request(&mut ws, "subscribe");
        subscribe_ok(&mut ws, &sub, 4);
        h.until(|s| session_seq(s, "s1") == Some(4));
        drop(ws);
        h.drop_listener();

        // Each failed attempt notifies twice; 3 notifications guarantee at least two attempts.
        h.wait_lines(3, "two refused connects", |l| {
            l.starts_with("could not connect")
        });

        h.rebind();
        let mut ws = h.accept();
        welcome(&mut ws, TOKEN);
        let records = request(&mut ws, "records.subscribe");
        err_req(&mut ws, &records, "unknown_op");
        let subscribe = next_text(&mut ws);
        assert!(
            subscribe.contains(&after_param("s1", 4)),
            "refused open: {subscribe}"
        );
        assert_eq!(h.disconnect_and_join(ws), "reconnecting");
    }
}

#[test]
fn active_wakeup_replaces_dead_socket_and_preserves_pre_welcome_connect() {
    // Post-welcome wake-up drops a silent socket without waiting the 45 s silence bound.
    {
        let (listener, port) = bind();
        let (welcomed, at_welcome) = channel();
        let (accepted, at_accept) = channel();
        let (stop, stopped) = channel::<()>();
        let stub = std::thread::spawn(move || {
            // No read timeout: only the wake-up should end this socket.
            let mut ws = accept(listener.accept().unwrap().0).unwrap();
            welcome(&mut ws, TOKEN);
            for _ in 0..3 {
                let _ = ws.read();
            }
            welcomed.send(()).unwrap();
            assert!(ws.read().is_err());
            let mut ws = accept(listener.accept().unwrap().0).unwrap();
            welcome(&mut ws, TOKEN);
            accepted.send(()).unwrap();
            let _ = stopped.recv();
        });
        let mut h = Harness::spawn(stub::fixed(&stub::local(port)), WAITS);
        at_welcome.recv().unwrap();
        let started = Instant::now();
        h.became_active();
        at_accept
            .recv_timeout(WAITS.pause + SHORT_MARGIN)
            .expect("dead socket replaced");
        assert!(
            started.elapsed() < WAITS.pause + SHORT_MARGIN,
            "{:?}",
            started.elapsed()
        );
        h.drop_commands();
        stop.send(()).unwrap();
        stub.join().unwrap();
        h.join();
    }

    // Pre-welcome wake-up does not tear down the initial connection.
    {
        let mut h = Harness::listen_with(TOKEN, WAITS, net::became_active);
        let mut ws = h.accept();
        let (_saved, live) = no_hub(&mut ws, TOKEN);
        ok_req(&mut ws, &live, LIVE_SESSIONS);
        assert_eq!(h.disconnect_and_join(ws), "reconnecting");
        assert_eq!(h.lock().live.len(), 1);
    }
}

#[test]
fn drop_in_pause_exits_without_reconnecting() {
    let pause = Duration::from_secs(6);

    // Dropping the host during a reconnect pause ends immediately with no second connect.
    {
        let (listener, port) = bind();
        let mut h = Harness::spawn(stub::fixed(&stub::local(port)), pause_waits(pause));
        let mut ws = accept_ws(&listener);
        welcome(&mut ws, TOKEN);
        let _ = ws.read();
        let _ = ws.read();
        close_clean(&mut ws);
        drop(ws);
        h.wait_lines(2, "reconnecting twice", |l| l == "reconnecting");
        let dropped = Instant::now();
        assert_eq!(h.join(), "reconnecting");
        assert!(
            dropped.elapsed() < pause - SHORT_MARGIN,
            "reconnect: {:?}",
            dropped.elapsed()
        );
        listener.set_nonblocking(true).unwrap();
        assert!(
            listener.accept().is_err(),
            "the server took a second connection"
        );
    }

    // Dropping the host while the server source fails ends the pause immediately.
    {
        let down = "no server runs for the data folder";
        let mut h = Harness::spawn(move || Err(down.into()), pause_waits(pause));
        h.wait_line(down);
        let dropped = Instant::now();
        assert_eq!(h.join(), down);
        assert!(
            dropped.elapsed() < pause - SHORT_MARGIN,
            "source fail: {:?}",
            dropped.elapsed()
        );
    }
}

#[test]
fn records_feed_subscribe_changes_and_live_suppression() {
    let (h, mut ws) = Harness::welcomed(WAITS);

    // Welcome asks for records.subscribe first with empty params.
    let records = next_request(&mut ws);
    assert_eq!(op_of(&records), Some("records.subscribe"));
    assert_params(&records, "{}");
    ok_req(
        &mut ws,
        &records,
        &records_reply(
            &[
                record("s1", "fix the build", "", "waiting", 100),
                record("s2", "", "go", "idle", 200),
            ],
            true,
        ),
    );
    h.until(|s| s.records && s.client.records().rows().len() == 2);
    {
        let shared = h.lock();
        let rows = shared.client.records().rows();
        assert_eq!(
            (rows[0].session.as_str(), rows[0].status),
            ("s1", Status::Waiting)
        );
        assert_eq!(rows[1].session, "s2");
        assert!(shared.client.records().more());
        assert_no_records_line(&shared);
    }

    // A server with a feed gets no sessions.live; Command::Live sends nothing.
    let saved = request(&mut ws, "sessions.saved");
    assert!(
        silent(&mut ws),
        "feed connection should not ask sessions.live"
    );
    ok_req(&mut ws, &saved, &saved_page("a", "first", None));
    h.until(|s| s.saved.len() == 1);
    h.send(Command::Live);
    h.send(Command::Saved { after: None });
    assert_eq!(op_of(&next_request(&mut ws)), Some("sessions.saved"));

    // A new connection resubscribes while keeping previous rows until the reply.
    drop(ws);
    let mut ws = h.accept();
    welcome(&mut ws, TOKEN);
    let again = request(&mut ws, "records.subscribe");
    {
        let shared = h.lock();
        assert!(shared.records);
        assert_eq!(shared.client.records().rows().len(), 2);
    }
    ok_req(&mut ws, &again, &idle_reply("s2", 200));
    h.until(|s| {
        let rows = s.client.records().rows();
        s.records && rows.len() == 1 && rows[0].session == "s2"
    });

    // A record change notifies the host and moves a waiting row first.
    let waiting = record("s1", "", "", "waiting", 400);
    send_text(
        &mut ws,
        format!(r#"{{"type":"record","change":{{"kind":"changed","record":{waiting}}}}}"#),
    );
    h.until(|s| {
        let rows = s.client.records().rows();
        rows.len() == 2
            && rows[0].session == "s1"
            && rows[0].status == Status::Waiting
            && rows[1].session == "s2"
    });
}

#[test]
fn records_feed_recovery_and_fallback() {
    // Transient errors retry, and repeated records_end resubscribes after the pause.
    {
        let waits = pause_waits(Duration::from_millis(150));
        let (h, mut ws) = Harness::welcomed(waits);
        for code in ["timeout", "busy"] {
            let req = request(&mut ws, "records.subscribe");
            err_req(&mut ws, &req, code);
        }
        let req = request(&mut ws, "records.subscribe");
        ok_req(&mut ws, &req, &idle_reply("s1", 1));
        h.until(|s| s.records && s.client.records().rows().len() == 1);

        for (session, active_at, check_pause) in [("s2", 2, true), ("s3", 3, false)] {
            let ended = Instant::now();
            send_text(&mut ws, r#"{"type":"records_end"}"#);
            let req = request(&mut ws, "records.subscribe");
            if check_pause {
                assert!(ended.elapsed() >= waits.pause, "{:?}", ended.elapsed());
                assert!(h.lock().records);
            }
            ok_req(&mut ws, &req, &idle_reply(session, active_at));
            h.until(|s| {
                let rows = s.client.records().rows();
                s.records && rows.len() == 1 && rows[0].session == session
            });
        }
    }

    // Server without a Hub falls back to sessions.live.
    {
        let (h, mut ws) = Harness::welcomed(WAITS);
        let records = next_request(&mut ws);
        err_req(&mut ws, &records, "unknown_op");
        let live = request(&mut ws, "sessions.live");
        ok_req(&mut ws, &live, LIVE_SESSIONS);
        h.until(|s| s.live.len() == 1);
        let shared = h.lock();
        assert!(!shared.records);
        assert_no_records_line(&shared);
    }

    // Non-transient error reports a single status line and does not retry.
    {
        let (h, mut ws) = Harness::welcomed(WAITS);
        let records = next_request(&mut ws);
        err_req(&mut ws, &records, "too_many_subscriptions");
        let _saved = request(&mut ws, "sessions.saved");
        h.until(|s| s.line.contains("too_many_subscriptions"));
        {
            let shared = h.lock();
            assert!(!shared.records);
            assert_no_records_line(&shared);
        }
        assert!(silent(&mut ws), "non-transient error should not retry");
    }
}

#[test]
fn operations_update_request_lines_and_send_outcomes() {
    let (mut h, mut ws) = Harness::started(WAITS);

    // Prompt sends its text, moves Pending -> Ok, and reports SendOutcome::Ok.
    h.send_op(Some(3), Operation::prompt("s1", "a text").unwrap());
    let prompt = request(&mut ws, "prompt");
    assert_params(&prompt, r#"{"session":"s1","text":"a text"}"#);
    h.until(|s| has_req(s, "prompt", &RequestState::Pending));
    ok_req(&mut ws, &prompt, "{}");
    h.until(|s| has_req(s, "prompt", &RequestState::Ok));
    {
        let shared = h.lock();
        assert_eq!(
            shared
                .requests
                .iter()
                .find(|l| l.op == "prompt")
                .unwrap()
                .label,
            "prompt \"a text\""
        );
        assert!(
            shared.outcomes.contains(&(3, SendOutcome::Ok)),
            "{:?}",
            shared.outcomes
        );
    }

    // Server error populates the request line with code and text.
    h.send_op(None, Operation::abort("s1"));
    let abort = request(&mut ws, "abort");
    err_req(&mut ws, &abort, "session_not_found");
    let expected_err = err_state("session_not_found", "x");
    h.until(|s| has_req(s, "abort", &expected_err));

    // Lost reply on a composer send fails its outcome so the input keeps its text.
    h.send_op(Some(5), Operation::prompt("s1", "lost").unwrap());
    let _prompt = request(&mut ws, "prompt");
    drop(ws);
    h.drop_listener();
    h.until(|s| has_failed(s, 5, "the reply was lost"));
}

#[test]
fn disconnect_marks_inflight_unknown_and_rejects_offline_sends() {
    let (mut h, mut ws) = Harness::started(WAITS);

    // In-flight request becomes Unknown when the connection drops.
    h.send_op(None, Operation::abort("s1"));
    let _abort = request(&mut ws, "abort");
    drop(ws);
    h.drop_listener();
    h.until(|s| s.line != "connected" && has_req(s, "abort", &RequestState::Unknown));

    // A send between connections is rejected locally as `not sent`.
    h.send_op(Some(9), Operation::prompt("s1", "kept").unwrap());
    let not_sent = err_state("not sent", "the connection is not ready");
    h.until(|s| has_failed(s, 9, "the connection is not ready"));
    {
        let shared = h.lock();
        let line = shared
            .requests
            .iter()
            .find(|l| l.state == not_sent)
            .unwrap();
        assert_eq!(
            (line.op.as_str(), line.label.as_str()),
            ("prompt", "prompt \"kept\"")
        );
    }

    // Reconnect never resends abort or prompt and preserves both request lines.
    h.rebind();
    let mut ws = h.accept();
    reconnect_no_hub(&mut ws, TOKEN);
    let shared = h.lock();
    let ops: Vec<&str> = shared.requests.iter().map(|l| l.op.as_str()).collect();
    assert_eq!(
        ops,
        [
            "sessions.saved",
            "sessions.live",
            "abort",
            "prompt",
            "sessions.live"
        ]
    );
    assert!(has_req(&shared, "abort", &RequestState::Unknown));
    assert!(
        has_req(&shared, "prompt", &not_sent),
        "{:?}",
        shared.requests
    );
    assert_eq!(shared.line, "connected");
}

#[test]
fn custom_op_ok_error_and_lost_reply() {
    let (mut h, mut ws) = Harness::started(WAITS);
    let send_todo = |ws: &mut WebSocket<TcpStream>, send: u64| -> Json {
        h.send_op(
            Some(send),
            Operation::custom_json("todo.add", r#"{"title":"milk"}"#).unwrap(),
        );
        let req = request(ws, "todo.add");
        assert_eq!(
            req.get("params").map(Json::encode).as_deref(),
            Some(r#"{"title":"milk"}"#),
            "send {send}"
        );
        req
    };

    // Ok reply arrives with its send number and updates line + outcome.
    let req = send_todo(&mut ws, 7);
    ok_req(&mut ws, &req, r#"{"id":4,"tags":["a"]}"#);
    h.until(|s| !s.replies.is_empty());
    {
        let mut shared = h.lock();
        assert_eq!(
            shared.replies,
            [custom_reply(7, "todo.add", r#"{"id":4,"tags":["a"]}"#)]
        );
        assert!(shared.outcomes.contains(&(7, SendOutcome::Ok)));
        let line = shared.requests.iter().find(|l| l.op == "todo.add").unwrap();
        assert_eq!(
            (&line.state, line.label.as_str()),
            (&RequestState::Ok, "todo.add")
        );
        shared.replies.clear();
    }

    // Extension error code is preserved rather than treated as a wire break.
    let req = send_todo(&mut ws, 8);
    err_req(&mut ws, &req, "todo_list_full");
    h.until(|s| has_failed(s, 8, "todo_list_full: x"));
    {
        let shared = h.lock();
        assert!(shared.replies.is_empty());
        assert!(has_req(
            &shared,
            "todo.add",
            &err_state("todo_list_full", "x")
        ));
    }

    // Lost reply fails the send and marks the request line Unknown.
    let _req = send_todo(&mut ws, 9);
    drop(ws);
    h.drop_listener();
    h.until(|s| has_failed(s, 9, "the reply was lost"));
    let shared = h.lock();
    assert!(shared.replies.is_empty());
    assert!(has_req(&shared, "todo.add", &RequestState::Unknown));
}

#[test]
fn expired_custom_ops_recover_slots_and_ignore_late_replies() {
    let waits = Waits {
        custom_timeout: Duration::from_millis(80),
        poll: Duration::from_millis(10),
        ..WAITS
    };
    let (h, mut ws) = Harness::started(waits);

    let mut expired_ids = vec![];
    for send in 1..=16 {
        h.send_op(
            Some(send),
            Operation::custom_json("todo.hang", &format!(r#"{{"n":{send}}}"#)).unwrap(),
        );
        expired_ids.push(id_of(&request(&mut ws, "todo.hang")).to_owned());
    }
    h.until(|s| (1..=16).all(|send| has_failed(s, send, "request timed out")));

    // Late reply for an expired id is ignored without dropping the connection.
    ok(&mut ws, &expired_ids[0], r#"{"stale":true}"#);

    // Slot recovered: a 17th custom op completes normally on the same connection.
    h.send_op(Some(17), Operation::custom_json("todo.ok", "{}").unwrap());
    let next = request(&mut ws, "todo.ok");
    ok_req(&mut ws, &next, r#"{"fresh":true}"#);
    h.until(|s| !s.replies.is_empty());
    assert_eq!(
        h.lock().replies,
        [custom_reply(17, "todo.ok", r#"{"fresh":true}"#)]
    );
}

#[test]
fn welcome_providers_and_start_operations_follow_created_sessions() {
    let (h, mut ws) = Harness::welcomed(WAITS);

    // `next_text` skips providers.list, so read raw frames to capture it.
    let providers = loop {
        if let Message::Text(text) = ws.read().unwrap()
            && text.contains(r#""op":"providers.list""#)
        {
            break json(&text);
        }
    };
    ok_req(
        &mut ws,
        &providers,
        r#"{"providers":[{"id":"fake","kind":"api","available":true,"models":["echo"]}]}"#,
    );
    h.until(|s| s.providers.len() == 1);
    assert_eq!(h.lock().providers[0].models, ["echo"]);

    // Plain start creates and follows s2.
    h.send_op(None, Operation::start(Some("/r"), None).unwrap());
    let start = request(&mut ws, "start");
    assert_params(&start, r#"{"cwd":"/r"}"#);
    ok_req(&mut ws, &start, r#"{"session":"s2"}"#);
    let sub = request(&mut ws, "subscribe");
    assert_params(&sub, r#"{"session":"s2","answers":true}"#);
    subscribe_ok(&mut ws, &sub, 1);
    h.until(|s| s.followed.as_deref() == Some("s2"));

    // Worktree start creates and follows s9.
    let worktree = NewWorktree {
        branch: "one".into(),
        base: None,
        start_from_origin: true,
    };
    h.send_op(
        None,
        Operation::start_worktree("/r", None, worktree).unwrap(),
    );
    let start = request(&mut ws, "start");
    ok_req(
        &mut ws,
        &start,
        r#"{"session":"s9","worktree":{"path":"/w/one","branch":"helyx/one"}}"#,
    );
    let sub = request(&mut ws, "subscribe");
    assert!(sub.encode().contains(r#""session":"s9""#), "{sub:?}");
    h.until(|s| s.followed.as_deref() == Some("s9"));
}

#[test]
fn saved_sessions_pagination_single_flight_and_preserves_order() {
    let h = Harness::listen(TOKEN, WAITS);
    let mut ws = h.accept();
    let (saved, live) = no_hub(&mut ws, TOKEN);
    ok_req(&mut ws, &live, r#"{"sessions":[]}"#);
    ok_req(&mut ws, &saved, &saved_page("a", "first", Some("c1")));
    h.until(|s| s.saved.len() == 1);

    // Refresh followed by a more before either reply keeps the refreshed page.
    h.send(Command::Saved { after: None });
    h.send(Command::Saved {
        after: Some("c1".into()),
    });
    let refresh = request(&mut ws, "sessions.saved");
    assert!(
        refresh
            .get("params")
            .and_then(|p| p.get("after"))
            .and_then(Json::as_str)
            .is_none(),
        "refresh params: {:?}",
        refresh.get("params")
    );
    ok_req(
        &mut ws,
        &refresh,
        &saved_page("a2", "first again", Some("c1")),
    );
    h.until(|s| s.saved.first().is_some_and(|session| session.id == "a2"));
    assert_eq!(h.lock().saved.len(), 1);

    // A more request sends after + limit and appends the next page.
    h.send(Command::Saved {
        after: Some("c1".into()),
    });
    let more = request(&mut ws, "sessions.saved");
    assert_params(&more, r#"{"after":"c1","limit":256}"#);
    ok_req(&mut ws, &more, &saved_page("b", "second", Some("c2")));
    h.until(|s| s.saved.len() == 2);
    assert_eq!(saved_ids(&h.lock()), ["a2", "b"]);

    // Two more requests queued before a reply do not replace earlier pages.
    for _ in 0..2 {
        h.send(Command::Saved {
            after: Some("c2".into()),
        });
    }
    let more = request(&mut ws, "sessions.saved");
    ok_req(&mut ws, &more, &saved_page("c", "third", None));
    h.until(|s| s.saved.len() == 3);
    let shared = h.lock();
    assert_eq!(saved_ids(&shared), ["a2", "b", "c"]);
    assert_eq!(shared.saved_next, None);
}

#[test]
fn server_source_restarts_and_recovers_from_missing_server() {
    // Source failing before first welcome and again after welcome keeps retrying until recovery.
    {
        let down = "no server runs for the data folder";
        let (mut h, state) =
            Harness::dynamic(Err(down.into()), pause_waits(Duration::from_millis(20)));
        h.wait_line(down);
        assert!(!h.is_finished(), "loop ended before first connection");

        let (listener, port) = bind();
        let server = stub::local(port);
        *state.lock().unwrap() = Ok(server.clone());
        let mut ws = accept_ws(&listener);
        start_no_hub(&mut ws, TOKEN);
        h.wait_line("connected");

        *state.lock().unwrap() = Err(down.into());
        close_clean(&mut ws);
        h.wait_line(down);
        assert!(!h.is_finished(), "loop ended after failed source");

        *state.lock().unwrap() = Ok(server);
        let mut ws = accept_ws(&listener);
        reconnect_no_hub(&mut ws, TOKEN);
        h.wait_line("connected");

        assert_eq!(h.disconnect_and_join(ws), "reconnecting");
        drop(listener);
    }

    // Restarted server at another port and token proves the new token and resumes with `after`.
    {
        let (listener1, port1) = bind();
        let (mut h, state) = Harness::dynamic_with(
            Ok(stub::local(port1)),
            pause_waits(Duration::from_millis(20)),
            |cmds| cmds.send(Command::Follow("s1".into())).unwrap(),
        );
        let mut ws = accept_ws(&listener1);
        welcome(&mut ws, TOKEN);
        let records = request(&mut ws, "records.subscribe");
        err_req(&mut ws, &records, "unknown_op");
        let saved = request(&mut ws, "sessions.saved");
        ok_req(&mut ws, &saved, r#"{"items":[],"next":null}"#);
        let mut saw_sub = false;
        for _ in 0..2 {
            let frame = next_request(&mut ws);
            match op_of(&frame) {
                Some("subscribe") => {
                    saw_sub = true;
                    subscribe_ok(&mut ws, &frame, 4);
                }
                Some("sessions.live") => ok_req(&mut ws, &frame, r#"{"sessions":[]}"#),
                other => panic!("unexpected op {other:?}"),
            }
        }
        assert!(saw_sub, "queued Follow before welcome did not subscribe");
        h.until(|s| session_seq(s, "s1") == Some(4));

        let (listener2, port2) = bind();
        *state.lock().unwrap() = Ok(server_with(port2, "tok-second"));
        close_clean(&mut ws);
        drop(ws);
        drop(listener1);
        h.wait_line("reconnecting");

        let mut ws = accept_ws(&listener2);
        welcome(&mut ws, "tok-second");
        let texts = [next_text(&mut ws), next_text(&mut ws)];
        let after = after_param("s1", 4);
        assert!(texts.iter().any(|t| t.contains(&after)), "{texts:?}");
        assert_eq!(h.lock().line, "connected");

        assert_eq!(h.disconnect_and_join(ws), "reconnecting");
        drop(listener2);
        let shared = h.lock();
        assert_eq!(
            (shared.followed.as_deref(), session_seq(&shared, "s1")),
            (Some("s1"), Some(4))
        );
    }
}

#[test]
fn terminal_source_and_auth_failures_stop_the_loop() {
    // Source returning a non-answering server stops before first welcome.
    {
        let (listener, port) = bind();
        drop(listener);
        let line = run_once(port);
        assert!(line.starts_with("could not connect"), "{line}");
    }

    // A 4401 from a second server stops the loop on its own while the host stays alive.
    {
        let (listener, port) = bind();
        let (mut h, state) = Harness::dynamic(
            Ok(stub::local(port)),
            pause_waits(Duration::from_millis(20)),
        );
        let mut ws = accept_ws(&listener);
        start_no_hub(&mut ws, TOKEN);
        let (listener2, port2) = bind();
        *state.lock().unwrap() = Ok(server_with(port2, "tok-second"));
        close_clean(&mut ws);
        drop(ws);
        drop(listener);

        let mut ws2 = accept_ws(&listener2);
        challenge(&mut ws2);
        let _hello = next_text(&mut ws2);
        close_with(&mut ws2, 4401, "token");
        assert_eq!(h.join_alive(), "the server refused the token");
    }
}
