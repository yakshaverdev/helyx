//! The models of the UI block vocabulary (`docs/features/ui-blocks.md`, "The
//! vocabulary"): every UI block of the wire conformance fixtures reads as a
//! model, and the fields of each kind at their bounds.

mod common;
use common::{at, j, load};
use helyx_client_core::event::EventData;
use helyx_client_core::frame::{self, OPS, Reply, ServerFrame, Subscribed};
use helyx_client_core::json::{self, Json};
use helyx_client_core::message::Ask;
use helyx_client_core::vocabulary::{
    Approval, Choice, DEFAULT_HTML_HEIGHT, HtmlBlock, LineKind, MAX_ARGUMENTS_BYTES,
    MAX_DIFF_LINES, MAX_HTML_HEIGHT, MIN_HTML_HEIGHT, Question, SHOWN_DIFF_LINES, UiBlock, View,
    head,
};
use serde_json::{Value, json};

/// The UI blocks of a valid frame of the fixtures: those of a tool result,
/// of a `ui_block` event, of a snapshot, and the request of an ask with a kind.
fn blocks_of(frame: ServerFrame) -> Vec<Json> {
    let ask = |ask: &Ask| ask.request.get("kind").map(|_| ask.request.clone());
    match frame {
        ServerFrame::Event { event, .. } => match event.data {
            Some(EventData::ToolExecutionEnd(message)) => message.ui_blocks,
            Some(EventData::UiBlock(shown)) => vec![shown.block],
            Some(EventData::Ask(a)) => ask(&a).into_iter().collect(),
            _ => vec![],
        },
        ServerFrame::Res {
            result:
                Ok(Reply::Subscribe {
                    subscribed: Subscribed::Snapshot(snapshot),
                    ..
                }),
            ..
        } => snapshot
            .messages
            .into_iter()
            .flat_map(|m| m.ui_blocks)
            .chain(snapshot.ui_blocks.into_iter().map(|s| s.block))
            .chain(snapshot.asks.iter().filter_map(ask))
            .collect(),
        _ => vec![],
    }
}

/// Every UI block of the valid cases of `server_frames.json`, by case name.
#[track_caller]
fn fixture_blocks() -> Vec<(String, Json)> {
    let fixture = load("server_frames.json");
    let mut found = vec![];
    for section in ["res", "event"] {
        for case in at(&fixture, section).as_array().unwrap() {
            if at(case, "expect") != &Json::from("valid") {
                continue;
            }
            let op = (case.get("op").and_then(Json::as_str))
                .map(|name| *OPS.iter().find(|op| **op == name).unwrap());
            let sent = json::decode(&at(case, "frame").encode()).unwrap();
            let parsed =
                frame::parse(&sent, |id| op.filter(|_| id == "1").map(frame::Sent::Known)).unwrap();
            let name = at(case, "name").as_str().unwrap().to_owned();
            found.extend(blocks_of(parsed).into_iter().map(|b| (name.clone(), b)));
        }
    }
    found
}

#[track_caller]
fn block_with(kind: &str, text: &str, fields: Value) -> UiBlock {
    let mut block = json!({"kind": kind, "text": text});
    block
        .as_object_mut()
        .unwrap()
        .extend(fields.as_object().unwrap().clone());
    UiBlock::read(&j(&block)).unwrap()
}

#[track_caller]
fn diff_view(fields: Value) -> View {
    block_with("diff", "the text", fields).view
}

/// A hunk of `n` context lines, from line 1.
fn context_hunk(n: usize) -> Value {
    json!({
        "old_start": 1, "old_lines": n, "new_start": 1, "new_lines": n,
        "lines": Value::Array(vec![json!(" x"); n])
    })
}

#[test]
fn every_ui_block_of_the_fixtures_reads_as_a_model() {
    let found = fixture_blocks();
    assert!(found.len() >= 8, "{}", found.len());
    for (name, value) in &found {
        let b = UiBlock::read(value).unwrap_or_else(|e| panic!("{name}: {e:?}"));
        assert_eq!(Some(b.kind.as_str()), at(value, "kind").as_str(), "{name}");
        assert_eq!(Some(b.text.as_str()), at(value, "text").as_str(), "{name}");
        assert_eq!(b.cut, value.get("cut") == Some(&Json::Bool(true)), "{name}");
    }
    // Each kind of the document draws natively, any other kind as its text.
    let view = |case: &str| {
        let (_, value) = found.iter().find(|(name, _)| name == case).unwrap();
        UiBlock::read(value).unwrap().view
    };
    let View::Form(form) = view("ask: a request of the kind form") else {
        panic!()
    };
    assert_eq!(
        form.questions,
        [Question {
            question: "Which?".into(),
            header: "Pick".into(),
            multi_select: false,
            options: vec![
                Choice {
                    label: "a".into(),
                    description: "".into()
                },
                Choice {
                    label: "b".into(),
                    description: "the other".into()
                },
            ],
        }]
    );
    assert_eq!(
        view("ask: a request of the kind approval"),
        View::Approval(Approval {
            tool: "bash".into(),
            provider: None,
            arguments: r#"{"command":"ls"}"#.into(),
        })
    );
    for case in [
        "ask: a form whose fields a client cannot read, which shows its text",
        "ui_block of a call",
        "ui_block of the turn, of a kind that the client does not know",
        "tool_execution_end: a result with UI blocks",
        "subscribe: a snapshot with the UI blocks of a call and of the turn",
    ] {
        assert!(
            found
                .iter()
                .filter(|(name, _)| name == case)
                .all(|(_, value)| UiBlock::read(value).unwrap().view == View::Text),
            "{case}"
        );
    }
}

#[test]
fn envelope_and_ask_block_gating() {
    for (case, value) in [
        ("not an object", json!("form")),
        ("missing text", json!({"kind": "form"})),
        ("uppercase kind", json!({"kind": "Form", "text": ""})),
        (
            "non-bool cut",
            json!({"kind": "form", "text": "", "cut": "yes"}),
        ),
    ] {
        assert!(UiBlock::read(&j(&value)).is_err(), "{case}");
    }
    let cut = block_with("future_kind", "x", json!({"cut": true}));
    assert!(cut.cut && cut.view == View::Text);

    let ask = |request: Value| {
        Ask::parse(&j(
            &json!({"ask_id": "k1", "call_id": "c1", "tool": "question", "request": request}),
        ))
        .unwrap()
    };
    assert_eq!(ask(json!({"questions": []})).block(), None);
    let block = ask(json!({"kind": "future_kind", "text": "pick one"}))
        .block()
        .unwrap();
    assert_eq!((block.text.as_str(), block.view), ("pick one", View::Text));
}

#[test]
fn form_reads_within_field_bounds() {
    let opt = |l: &str, d: &str| json!({"label": l, "description": d});
    let opts = |n: usize| Value::Array((0..n).map(|i| opt(&format!("o{i}"), "")).collect());
    let q_obj = |q: &str, h: &str, o: Value| json!({"question": q, "header": h, "multi_select": true, "options": o});
    let form = |qs: Value| block_with("form", "q", json!({"questions": qs})).view;
    let q = |t: &str, h: &str, n: usize| json!([q_obj(t, h, opts(n))]);
    let with = |a: Value, b: Value| json!([q_obj("q", "h", json!([a, b]))]);
    let ok = q_obj("q", "h", opts(2));

    let mut no_ms = q_obj("q", "h", opts(2));
    no_ms.as_object_mut().unwrap().remove("multi_select");
    let mut null_ms = no_ms.clone();
    null_ms["multi_select"] = Value::Null;

    for (case, questions, want) in [
        ("0 questions", json!([]), false),
        ("4 questions", json!([ok, ok, ok, ok]), true),
        ("5 questions", json!([ok, ok, ok, ok, ok]), false),
        ("non-array questions", json!("q"), false),
        ("empty question", q("", "h", 2), false),
        ("1000-byte question", q(&"é".repeat(500), "h", 2), true),
        (
            "1001-byte question",
            q(&format!("{}a", "é".repeat(500)), "h", 2),
            false,
        ),
        ("empty header", q("q", "", 2), false),
        ("12-char header", q("q", &"é".repeat(12), 2), true),
        ("13-char header", q("q", &"é".repeat(13), 2), false),
        ("1 option", q("q", "h", 1), false),
        ("4 options", q("q", "h", 4), true),
        ("5 options", q("q", "h", 5), false),
        (
            "60-byte label",
            with(opt(&"l".repeat(60), ""), opt("b", "")),
            true,
        ),
        (
            "61-byte label",
            with(opt(&"l".repeat(61), ""), opt("b", "")),
            false,
        ),
        ("empty label", with(opt("", ""), opt("b", "")), false),
        (
            "duplicate label",
            with(opt("a", ""), opt("a", "other")),
            false,
        ),
        (
            "300-byte description",
            with(opt("a", &"d".repeat(300)), opt("b", "")),
            true,
        ),
        (
            "301-byte description",
            with(opt("a", &"d".repeat(301)), opt("b", "")),
            false,
        ),
        (
            "missing description",
            with(json!({"label": "a"}), opt("b", "")),
            false,
        ),
        ("null multi_select", json!([null_ms]), false),
    ] {
        assert_eq!(matches!(form(questions), View::Form(_)), want, "{case}");
    }
    let View::Form(read) = form(json!([no_ms])) else {
        panic!()
    };
    assert!(!read.questions[0].multi_select);
}

#[test]
fn approval_fields_and_text_head_bound() {
    let approval = |fields: Value| block_with("approval", "allow bash?", fields).view;
    let View::Approval(of) = approval(json!({"tool": "t", "provider": "p", "arguments": "{}"}))
    else {
        panic!()
    };
    assert_eq!(of.provider.as_deref(), Some("p"));
    assert!(matches!(
        approval(json!({"tool": "t", "arguments": "{}"})),
        View::Approval(Approval { provider: None, .. })
    ));
    for (case, fields) in [
        ("missing tool", json!({"arguments": "{}"})),
        ("missing arguments", json!({"tool": "t"})),
        (
            "non-string arguments",
            json!({"tool": "t", "arguments": {}}),
        ),
        (
            "non-string provider",
            json!({"tool": "t", "provider": 1, "arguments": "{}"}),
        ),
    ] {
        assert_eq!(approval(fields), View::Text, "{case}");
    }

    const N: usize = MAX_ARGUMENTS_BYTES;
    for (case, text, want) in [
        ("at bound", "a".repeat(N), (N, false)),
        ("one over", "a".repeat(N + 1), (N, true)),
    ] {
        let (kept, more) = head(&text, N);
        assert_eq!((kept.len(), more), want, "{case}");
    }
    for wide in ["é", "€", "𝄞"] {
        for before in 1..wide.len() {
            let across = format!("{}{wide}", "a".repeat(N - before));
            let (kept, more) = head(&across, N);
            assert_eq!((kept.len(), more), (N - before, true), "{wide}:-{before}");
        }
    }
    assert_eq!(head("", 0), ("", false));
}

#[test]
fn diff_reads_hunks_line_numbers_and_multibyte() {
    use LineKind::{Added, Context, Removed};
    let View::Diff(diff) = diff_view(json!({
        "path": "lib/a.ex",
        "added": 3,
        "removed": 2,
        "hunks": [
            {"old_start": 10, "old_lines": 2, "new_start": 10, "new_lines": 2,
             "lines": [" a", "-b", "+c"]},
            {"old_start": 20, "old_lines": 2, "new_start": 22, "new_lines": 2,
             "lines": [" d", "-e", "+f"]},
            {"old_start": 1, "old_lines": 0, "new_start": 1, "new_lines": 1,
             "lines": ["+é𝄞"]}
        ]
    })) else {
        panic!()
    };
    let lines = |i: usize| -> Vec<_> {
        diff.hunks[i]
            .lines
            .iter()
            .map(|l| (l.kind, l.text.as_str(), l.old, l.new))
            .collect()
    };
    assert_eq!(diff.path, "lib/a.ex");
    assert_eq!((diff.added, diff.removed), (3, 2));
    assert_eq!(
        lines(0),
        [
            (Context, "a", Some(10), Some(10)),
            (Removed, "b", Some(11), None),
            (Added, "c", None, Some(11)),
        ]
    );
    assert_eq!((diff.hunks[1].old_start, diff.hunks[1].new_start), (20, 22));
    assert_eq!(
        lines(1),
        [
            (Context, "d", Some(20), Some(22)),
            (Removed, "e", Some(21), None),
            (Added, "f", None, Some(23)),
        ]
    );
    assert_eq!(lines(2), [(Added, "é𝄞", None, Some(1))]);
}

#[test]
fn diff_bounds_and_unreadable_fallback() {
    let diff_of =
        |hunks: Value| diff_view(json!({"path": "p", "added": 0, "removed": 0, "hunks": hunks}));
    let shown = |case: &str, n: Option<usize>| {
        let hunks = n.map(context_hunk).into_iter().collect::<Vec<_>>();
        let View::Diff(diff) = diff_of(json!(hunks)) else {
            panic!("{case}")
        };
        let (shown, more) = diff.shown();
        let lines: usize = shown.iter().map(|(_, lines)| lines.len()).sum();
        (diff.hunks.len(), lines, more)
    };
    for (case, n, want) in [
        ("empty hunks", None, (0, 0, 0)),
        (
            "at shown cap",
            Some(SHOWN_DIFF_LINES),
            (1, SHOWN_DIFF_LINES, 0),
        ),
        (
            "over shown cap",
            Some(SHOWN_DIFF_LINES + 1),
            (1, SHOWN_DIFF_LINES, 1),
        ),
    ] {
        assert_eq!(shown(case, n), want, "{case}");
    }

    let two = |a, b| diff_of(json!([context_hunk(a), context_hunk(b)]));
    let View::Diff(diff) = two(MAX_DIFF_LINES - 1, 1) else {
        panic!()
    };
    assert_eq!(
        diff.hunks.iter().map(|h| h.lines.len()).sum::<usize>(),
        MAX_DIFF_LINES
    );
    assert_eq!(two(MAX_DIFF_LINES, 1), View::Text);

    let bad_hunk = |h: Value| json!({"path": "p", "added": 0, "removed": 0, "hunks": [h]});
    let h = |lines: Value| json!({"old_start": 1, "old_lines": 1, "new_start": 1, "new_lines": 1, "lines": lines});
    for (case, fields) in [
        ("no path", json!({"added": 0, "removed": 0, "hunks": []})),
        (
            "negative count",
            json!({"path": "p", "added": -1, "removed": 0, "hunks": []}),
        ),
        ("line without sign", bad_hunk(h(json!(["x"])))),
        ("non-list lines", bad_hunk(h(json!(" a")))),
        (
            "no old_start",
            bad_hunk(json!({"old_lines": 1, "new_start": 1, "new_lines": 1, "lines": [" a"]})),
        ),
    ] {
        let block = block_with("diff", "the text", fields);
        assert_eq!(block.view, View::Text, "{case}");
        assert_eq!(block.text, "the text", "{case}");
    }
}

#[test]
fn html_block_reads_clamps_and_falls_back() {
    let html = |fields: Value| block_with("html", "[html: T]", fields).view;
    assert_eq!(
        html(json!({"title": "Chart", "html": "<p>hi</p>", "height": 480})),
        View::Html(HtmlBlock {
            title: "Chart".into(),
            html: "<p>hi</p>".into(),
            height: 480
        })
    );
    for (case, fields, want_h) in [
        (
            "below min",
            json!({"html": "x", "height": 119}),
            MIN_HTML_HEIGHT,
        ),
        ("at min", json!({"html": "x", "height": 120}), 120),
        ("at max", json!({"html": "x", "height": 1_200}), 1_200),
        (
            "above max",
            json!({"html": "x", "height": 1_201}),
            MAX_HTML_HEIGHT,
        ),
        (
            "negative",
            json!({"html": "x", "height": -5}),
            DEFAULT_HTML_HEIGHT,
        ),
        (
            "non-number",
            json!({"html": "x", "height": "tall"}),
            DEFAULT_HTML_HEIGHT,
        ),
        (
            "null",
            json!({"html": "x", "height": null}),
            DEFAULT_HTML_HEIGHT,
        ),
        ("omitted", json!({"html": "x"}), 360),
    ] {
        let View::Html(block) = html(fields) else {
            panic!("{case}")
        };
        assert_eq!(block.height, want_h, "{case}");
        assert_eq!(block.title, "[html: T]", "{case}");
    }
    for (case, fields) in [
        ("missing html", json!({"title": "T"})),
        ("non-string html", json!({"html": 3})),
    ] {
        assert_eq!(html(fields), View::Text, "{case}");
    }
}
