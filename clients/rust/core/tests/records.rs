//! Runs `test/fixtures/wire/records.json` against the records fold of the
//! client core (`docs/features/live-records.md`): the reply, the `record` and
//! `records` frames, and the folds. A frame is decoded by the decoder of the
//! core, so an integer keeps its digits.

use helyx_client_core::frame::{self, Reply, ServerFrame};
use helyx_client_core::json::{self, Json, object};
use helyx_client_core::records::{self, Feed, InboxState, Record, RecordFrame, Status};

mod common;
use common::{at, load, matches};

#[track_caller]
fn text(value: &Json) -> &str {
    value.as_str().unwrap()
}

#[track_caller]
fn list(value: &Json) -> &[Json] {
    value.as_array().unwrap()
}

/// `value` as the server sends it: its text, decoded as a frame.
#[track_caller]
fn decode(value: &Json) -> Json {
    json::decode(&value.encode()).unwrap()
}

fn status(status: Status) -> &'static str {
    match status {
        Status::Idle => "idle",
        Status::Running => "running",
        Status::Waiting => "waiting",
        Status::Stopped => "stopped",
    }
}

fn inbox(state: InboxState) -> &'static str {
    match state {
        InboxState::Working => "working",
        InboxState::Waiting => "waiting",
        InboxState::Active => "active",
        InboxState::Settled => "settled",
        InboxState::Archived => "archived",
    }
}

/// The state of the feed in the shape of an `expect` of the fixture.
fn observe(feed: &Feed) -> Json {
    let col = |f: fn(&Record) -> Json| Json::Array(feed.rows().iter().map(f).collect());
    object([
        ("rows", col(|r: &Record| Json::from(r.session.as_str()))),
        ("statuses", col(|r: &Record| Json::from(status(r.status)))),
        (
            "inboxes",
            col(|r: &Record| Json::from(inbox(r.inbox.state))),
        ),
        ("unread", col(|r: &Record| Json::Bool(r.inbox.unread))),
        ("pinned", col(|r: &Record| Json::Bool(r.inbox.pinned))),
        ("more", Json::Bool(feed.more())),
        ("ended", Json::Bool(feed.ended())),
    ])
}

#[track_caller]
fn assert_feed(name: &str, feed: &Feed, expect: &Json) {
    let held = observe(feed);
    assert!(matches(expect, &held), "{name}: {}", held.encode());
}

#[track_caller]
fn apply(name: &str, feed: &mut Feed, parsed: ServerFrame) {
    match parsed {
        ServerFrame::Res {
            result: Ok(Reply::Records { records, more }),
            ..
        } => *feed = Feed::subscribed(records, more),
        ServerFrame::Record(RecordFrame::Change(change)) => feed.applied(change),
        ServerFrame::Record(RecordFrame::Full { records, more }) => feed.full(records, more),
        ServerFrame::RecordsEnd => feed.end(),
        other => panic!("{name}: {other:?}"),
    }
}

#[test]
fn reply_and_frames() {
    let fixture = load("records.json");
    for (section, sent) in [
        ("reply", Some(frame::Sent::Known("records.subscribe"))),
        ("frames", None),
    ] {
        for case in list(at(&fixture, section)) {
            let name = text(at(case, "name"));
            let mut feed = case.get("start").map_or_else(Feed::default, |start| {
                let records = list(start)
                    .iter()
                    .map(|v: &Json| records::parse_record(&decode(v)).unwrap())
                    .collect();
                Feed::subscribed(records, false)
            });
            let parsed = frame::parse(&decode(at(case, "frame")), |_| sent);
            let expect = at(case, "expect");
            if let Json::String(what) = expect {
                assert_eq!(what, "broken", "{name}");
                assert!(parsed.is_err(), "{name}");
                continue;
            }
            let frame = parsed.unwrap_or_else(|broken| panic!("{name}: {broken:?}"));
            if sent.is_some() {
                let is_res = matches!(frame, ServerFrame::Res { .. });
                assert!(is_res, "{name}: {frame:?}");
            }
            apply(name, &mut feed, frame);
            assert_feed(name, &feed, expect);
        }
    }
}

#[test]
fn folds() {
    for case in list(at(&load("records.json"), "folds")) {
        let name = text(at(case, "name"));
        let mut feed = Feed::default();
        let mut in_flight: Option<(String, frame::Sent<'static>)> = None;

        for step in list(at(case, "steps")) {
            if let Some(request) = step.get("client") {
                assert_eq!(text(at(request, "op")), "records.subscribe", "{name}");
                let params = at(request, "params");
                let empty = Json::Object(vec![]);
                assert!(matches(params, &empty), "{name}: {}", params.encode());
                in_flight = Some((
                    text(at(request, "id")).to_owned(),
                    frame::Sent::Known("records.subscribe"),
                ));
            } else if let Some(server) = step.get("server") {
                let parsed = frame::parse(&decode(server), |id| {
                    in_flight
                        .as_ref()
                        .filter(|(request, _)| request == id)
                        .map(|(_, op)| *op)
                })
                .unwrap_or_else(|broken| panic!("{name}: {broken:?}"));

                if matches!(parsed, ServerFrame::Res { .. }) {
                    in_flight = None;
                }
                apply(name, &mut feed, parsed);
            } else if let Some(expect) = step.get("expect") {
                assert_feed(name, &feed, expect);
            } else {
                assert!(step.get("close").is_some(), "{name}: {}", step.encode());
            }
        }
    }
}

fn record(session: &str, status: Status, active_at: u64) -> Record {
    Record {
        session: session.into(),
        owner: records::User {
            id: "u1".into(),
            name: "ada".into(),
        },
        project: None,
        title: String::new(),
        labels: vec![],
        visibility: records::Visibility::Private,
        archived: false,
        created_at: 1,
        updated_at: 1,
        cwd: Some("/tmp".into()),
        model: "fake/echo".into(),
        prompt: String::new(),
        active_at,
        parent: None,
        status,
        inbox: Default::default(),
    }
}

#[test]
fn the_fold_stays_at_its_bound() {
    let max = records::MAX_ROWS;
    let base: Vec<Record> = (0..max)
        .map(|n| record(&format!("i{n}"), Status::Idle, n as u64 + 1))
        .collect();
    for (label, session, status, active_at, kept) in [
        (
            "stopped drops before idle even when newer",
            "s0",
            Status::Stopped,
            max as u64 + 10,
            false,
        ),
        ("oldest non-waiting drops", "old", Status::Idle, 0, false),
        (
            "waiting stays while another can drop",
            "waits",
            Status::Waiting,
            0,
            true,
        ),
    ] {
        let mut rows = base.clone();
        rows.push(record(session, status, active_at));
        let feed = Feed::subscribed(rows, false);
        assert_eq!(feed.rows().len(), max, "{label}");
        let present = feed.rows().iter().any(|row| row.session == session);
        assert_eq!(present, kept, "{label}");
    }
}
