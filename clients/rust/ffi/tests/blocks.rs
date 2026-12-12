//! The block and answer conversions of the bindings (`docs/features/ios-app.md`,
//! "What the Swift views need"): a form, an approval, a diff, a secret, a
//! kind that the core does not know, and a non-block value; each typed
//! answer; the open ask of a session.

use helyx_client_core::json::{Json, decode};
use helyx_client_ffi::{
    Ask, AskAnswer, BlockView, DiffHunk, DiffLine, DiffLineKind, FormAnswerItem, FormOption,
    FormQuestion, answer_json, answering, view,
};

fn read(json: &str) -> BlockView {
    view(&decode(json).expect("valid test JSON"))
}

/// An ask whose request is the parsed view of `request`.
fn ask(ask_id: &str, request: &str) -> Ask {
    Ask {
        ask_id: ask_id.into(),
        call_id: "c1".into(),
        tool: "question".into(),
        request: read(request),
    }
}

#[test]
fn a_form_reads_its_questions_and_options() {
    let block = read(
        r#"{"kind":"form","text":"1 question","questions":[{"question":"Which?","header":"Pick",
           "options":[{"label":"a","description":""},{"label":"b","description":"the other"}],
           "multi_select":true}]}"#,
    );
    assert_eq!(
        block,
        BlockView::Form {
            text: "1 question".into(),
            questions: vec![FormQuestion {
                question: "Which?".into(),
                header: "Pick".into(),
                options: vec![
                    FormOption {
                        label: "a".into(),
                        description: "".into(),
                    },
                    FormOption {
                        label: "b".into(),
                        description: "the other".into(),
                    },
                ],
                multi_select: true,
            }],
        }
    );
}

#[test]
fn an_approval_reads_its_tool_provider_and_arguments() {
    assert_eq!(
        read(
            r#"{"kind":"approval","text":"allow bash?","tool":"bash","arguments":"{\"command\":\"ls\"}"}"#,
        ),
        BlockView::Approval {
            text: "allow bash?".into(),
            tool: "bash".into(),
            provider: None,
            arguments: r#"{"command":"ls"}"#.into(),
        }
    );
    assert_eq!(
        read(
            r#"{"kind":"approval","text":"allow ls?","tool":"ls","provider":"p","arguments":"{}"}"#,
        ),
        BlockView::Approval {
            text: "allow ls?".into(),
            tool: "ls".into(),
            provider: Some("p".into()),
            arguments: "{}".into(),
        }
    );
}

#[test]
fn another_kind_is_its_text_and_keeps_its_kind() {
    assert_eq!(
        read(r#"{"kind":"diff","text":"a diff","cut":true}"#),
        BlockView::Text {
            kind: "diff".into(),
            text: "a diff".into(),
        }
    );
    // A kind that the core knows, whose fields it cannot read: its text.
    assert_eq!(
        read(
            r#"{"kind":"form","text":"1 question","questions":[{"question":"q","header":"h",
               "options":[{"label":"only","description":""}],"multi_select":false}]}"#,
        ),
        BlockView::Text {
            kind: "form".into(),
            text: "1 question".into(),
        }
    );
}

#[test]
fn a_value_that_is_not_a_block_is_a_text_with_no_kind() {
    assert_eq!(
        read(r#"{"kind":"Form","text":"x"}"#),
        BlockView::Text {
            kind: "".into(),
            text: r#"{"kind":"Form","text":"x"}"#.into(),
        }
    );
    assert_eq!(
        view(&Json::String("not a block".into())),
        BlockView::Text {
            kind: "".into(),
            text: r#""not a block""#.into(),
        }
    );
}

#[test]
fn a_value_that_is_not_a_block_is_cut_at_the_bound_of_a_block() {
    let bound = helyx_client_core::ui_block::MAX_BYTES;
    let over = Json::String(format!("a{}", "é".repeat(bound)));
    let encoded = over.encode();
    let BlockView::Text { text: shown, .. } = view(&over) else {
        panic!("a value that is not a block");
    };
    assert!(shown.len() <= bound);
    assert!(encoded.starts_with(&shown));
}

#[test]
fn a_form_answer_is_one_item_for_each_question_in_order() {
    assert_eq!(
        answer_json(AskAnswer::Form {
            items: vec![
                FormAnswerItem {
                    selected: vec!["a".into(), "b".into()],
                    other: None,
                },
                FormAnswerItem {
                    selected: vec![],
                    other: Some("Other".into()),
                },
            ],
        })
        .encode(),
        r#"{"answers":[{"selected":["a","b"]},{"other":"Other"}]}"#
    );
    // An item with no pick and no text leaves both keys out.
    assert_eq!(
        answer_json(AskAnswer::Form {
            items: vec![FormAnswerItem {
                selected: vec![],
                other: None,
            }],
        })
        .encode(),
        r#"{"answers":[{}]}"#
    );
}

#[test]
fn an_approval_answer_is_allow_or_deny() {
    assert_eq!(
        answer_json(AskAnswer::Approval { allow: true }).encode(),
        r#"{"decision":"allow"}"#
    );
    assert_eq!(
        answer_json(AskAnswer::Approval { allow: false }).encode(),
        r#"{"decision":"deny"}"#
    );
}

#[test]
fn the_open_ask_is_the_oldest_of_a_kind_that_the_host_reads() {
    let form = r#"{"kind":"form","text":"1 question","questions":[{"question":"q","header":"h",
                  "options":[{"label":"a","description":""},{"label":"b","description":""}],
                  "multi_select":false}]}"#;
    let approval = r#"{"kind":"approval","text":"allow bash?","tool":"bash","arguments":"{}"}"#;
    let diff = r#"{"kind":"diff","text":"a diff"}"#;
    let no_kind = r#"{"questions":[]}"#;
    // A kind that the host cannot answer, and an ask with no kind, are
    // skipped; the oldest form or approval is the open one.
    let asks = [
        ask("a1", diff),
        ask("a2", no_kind),
        ask("a3", form),
        ask("a4", approval),
    ];
    assert_eq!(answering(&asks), Some("a3".into()));
    assert_eq!(answering(&asks[2..]), Some("a3".into()));
    assert_eq!(answering(&asks[3..]), Some("a4".into()));
    assert_eq!(answering(&asks[..2]), None);
    assert_eq!(answering(&[]), None);
}

#[test]
fn a_diff_reads_its_shown_lines_and_counts_the_rest() {
    let block = read(
        r#"{"kind":"diff","text":"lib/a.ex +1 -1","path":"lib/a.ex","added":1,"removed":1,
           "hunks":[{"old_start":3,"old_lines":2,"new_start":3,"new_lines":2,
                     "lines":[" keep","-old","+new"]}]}"#,
    );
    assert_eq!(
        block,
        BlockView::Diff {
            text: "lib/a.ex +1 -1".into(),
            path: "lib/a.ex".into(),
            added: 1,
            removed: 1,
            hunks: vec![DiffHunk {
                old_start: 3,
                old_lines: 2,
                new_start: 3,
                new_lines: 2,
                lines: vec![
                    DiffLine {
                        kind: DiffLineKind::Context,
                        text: "keep".into(),
                        old: Some(3),
                        new: Some(3),
                    },
                    DiffLine {
                        kind: DiffLineKind::Removed,
                        text: "old".into(),
                        old: Some(4),
                        new: None,
                    },
                    DiffLine {
                        kind: DiffLineKind::Added,
                        text: "new".into(),
                        old: None,
                        new: Some(4),
                    },
                ],
            }],
            omitted_lines: 0,
            cut: false,
        }
    );
}

#[test]
fn a_long_diff_shows_the_lines_of_the_core_and_counts_the_rest() {
    let shown = helyx_client_core::vocabulary::SHOWN_DIFF_LINES;
    let lines: Vec<String> = (0..shown + 5).map(|n| format!(r#""+l{n}""#)).collect();
    let block = read(&format!(
        r#"{{"kind":"diff","text":"big","cut":true,"path":"a","added":{},"removed":0,
            "hunks":[{{"old_start":0,"old_lines":0,"new_start":1,"new_lines":{},"lines":[{}]}}]}}"#,
        shown + 5,
        shown + 5,
        lines.join(",")
    ));
    let BlockView::Diff {
        hunks,
        omitted_lines,
        cut,
        ..
    } = block
    else {
        panic!("a diff");
    };
    assert_eq!(hunks[0].lines.len(), shown);
    assert_eq!(omitted_lines, 5);
    assert!(cut);
}

#[test]
fn a_secret_reads_its_label_hint_and_delivery() {
    assert_eq!(
        read(
            r#"{"kind":"secret","text":"secret: API token","label":"API token","hint":"in the dashboard","delivery":"inline"}"#
        ),
        BlockView::Secret {
            text: "secret: API token".into(),
            label: "API token".into(),
            hint: Some("in the dashboard".into()),
            delivery: "inline".into(),
        }
    );
    // With no hint and no delivery: the default of the tool, a file.
    assert_eq!(
        read(r#"{"kind":"secret","text":"secret: pw","label":"pw"}"#),
        BlockView::Secret {
            text: "secret: pw".into(),
            label: "pw".into(),
            hint: None,
            delivery: "file".into(),
        }
    );
    // A secret with no label is its text.
    assert_eq!(
        read(r#"{"kind":"secret","text":"secret: ?"}"#),
        BlockView::Text {
            kind: "secret".into(),
            text: "secret: ?".into(),
        }
    );
}

#[test]
fn a_secret_answer_is_its_value_and_a_cancel_is_cancelled() {
    assert_eq!(
        answer_json(AskAnswer::Secret {
            value: "s3cr\"t".into()
        })
        .encode(),
        r#"{"value":"s3cr\"t"}"#
    );
    assert_eq!(
        answer_json(AskAnswer::Cancel).encode(),
        r#"{"cancelled":true}"#
    );
}

#[test]
fn a_secret_ask_is_one_that_the_host_answers() {
    let secret = r#"{"kind":"secret","text":"secret: pw","label":"pw"}"#;
    let diff = r#"{"kind":"diff","text":"a diff"}"#;
    assert_eq!(
        answering(&[ask("a1", diff), ask("a2", secret)]),
        Some("a2".into())
    );
}

#[test]
fn an_html_block_reads_its_title_html_and_clamped_height_and_is_not_an_ask() {
    let block = read(
        r#"{"kind":"html","text":"[html: Chart]","title":"Chart","html":"<p>hi</p>","height":5000}"#,
    );
    assert_eq!(
        block,
        BlockView::Html {
            text: "[html: Chart]".into(),
            title: "Chart".into(),
            html: "<p>hi</p>".into(),
            height: 1_200,
            cut: false,
        }
    );
    let html = r#"{"kind":"html","text":"[html: Chart]","html":"<p>hi</p>"}"#;
    assert_eq!(answering(&[ask("a1", html)]), None);
}
