//! The strings of the webview, checked into the operations of the client
//! core. The webview is a boundary: each name it sends is checked here, and
//! the core checks the values. It holds no Tauri type.

use helyx_client_core::json::{Json, decode};
use helyx_client_core::operation::{
    DiffScope, InteractionMode, Invalid, NewWorktree, Operation, Organize, PermissionMode,
};

fn invalid(error: Invalid) -> String {
    error.text().to_owned()
}

/// A permission mode of the composer: `supervised`, `auto_accept_edits`,
/// `auto`, or `full_access`.
pub fn permission_mode(name: &str) -> Result<PermissionMode, String> {
    match name {
        "supervised" => Ok(PermissionMode::Supervised),
        "auto_accept_edits" => Ok(PermissionMode::AutoAcceptEdits),
        "auto" => Ok(PermissionMode::Auto),
        "full_access" => Ok(PermissionMode::FullAccess),
        other => Err(format!("unknown permission mode {other:?}")),
    }
}

/// An interaction mode of the composer: `build` (or `default`), or `plan`.
pub fn interaction_mode(name: &str) -> Result<InteractionMode, String> {
    match name {
        "build" | "default" => Ok(InteractionMode::Default),
        "plan" => Ok(InteractionMode::Plan),
        other => Err(format!("unknown interaction mode {other:?}")),
    }
}

/// Both modes, each when given.
pub fn modes(
    permission: Option<&str>,
    interaction: Option<&str>,
) -> Result<(Option<PermissionMode>, Option<InteractionMode>), String> {
    Ok((
        permission.map(permission_mode).transpose()?,
        interaction.map(interaction_mode).transpose()?,
    ))
}

/// A message of the composer to `session`, by its `kind`: `prompt`, `steer`,
/// `follow_up`, `aside` (`/btw`), or `handoff` (`/handoff`, whose text is the
/// goal, and none when blank).
pub fn message(session: &str, text: &str, kind: &str) -> Result<Operation, String> {
    match kind {
        "prompt" => Operation::prompt(session, text),
        "steer" => Operation::steer(session, text),
        "follow_up" => Operation::follow_up(session, text),
        "aside" => Operation::session_aside(session, text, None),
        "handoff" => {
            let goal = Some(text.trim()).filter(|goal| !goal.is_empty());
            Operation::session_handoff(session, goal, None)
        }
        other => return Err(format!("unknown message kind {other:?}")),
    }
    .map_err(invalid)
}

/// A start, optionally in `cwd`. With `worktree`, `cwd` is required and the
/// session runs in a new worktree on the branch `helyx/<branch>`, at `base`, or
/// at the local HEAD when no base is given.
pub fn start(
    cwd: Option<&str>,
    model: Option<&str>,
    worktree: bool,
    base: Option<&str>,
    branch: &str,
    modes: (Option<PermissionMode>, Option<InteractionMode>),
    effort: Option<&str>,
) -> Result<Operation, String> {
    let cwd = cwd.filter(|s| !s.trim().is_empty());
    let tree = worktree.then(|| NewWorktree {
        branch: branch.to_owned(),
        base: base
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        start_from_origin: false,
    });
    Operation::start_with(
        cwd,
        model.filter(|s| !s.is_empty()),
        tree,
        modes.0,
        modes.1,
        effort,
    )
    .map_err(invalid)
}

/// The branch of a new worktree thread, from the time of its start in
/// milliseconds.
pub fn worktree_branch(unix_millis: u64) -> String {
    format!("thread-{unix_millis}")
}

/// The answer of an ask, from the JSON value of the webview.
pub fn answer(
    session: &str,
    ask_id: &str,
    answer: &serde_json::Value,
) -> Result<Operation, String> {
    let answer: Json = decode(&answer.to_string()).map_err(|_| invalid(Invalid::AnswerNotJson))?;
    Operation::answer(session, ask_id, answer).map_err(invalid)
}

/// An op that the bridge has no command for, such as the op of a product
/// extension, with the JSON-encoded params text of the webview checked
/// directly by the streaming bounded decoder.
pub fn custom(op: &str, params_json: &str) -> Result<Operation, String> {
    Operation::custom_json(op, params_json).map_err(invalid)
}

/// A triage action of the sidebar: `pin`, `unpin`, `snooze` (with
/// `snoozed_until` in Unix seconds), `unsnooze`, `settle`, `reopen`,
/// `archive`, or `mark_read`.
pub fn organize(action: &str, snoozed_until: Option<u64>) -> Result<Organize, String> {
    match (action, snoozed_until) {
        ("pin", _) => Ok(Organize::Pin),
        ("unpin", _) => Ok(Organize::Unpin),
        ("snooze", Some(until)) => Ok(Organize::Snooze(until)),
        ("snooze", None) => Err("a snooze needs its time".to_owned()),
        ("unsnooze", _) => Ok(Organize::Unsnooze),
        ("settle", _) => Ok(Organize::Settle),
        ("reopen", _) => Ok(Organize::Reopen),
        ("archive", _) => Ok(Organize::Archive),
        ("mark_read", _) => Ok(Organize::MarkRead(None)),
        (other, _) => Err(format!("unknown organize action {other:?}")),
    }
}

/// A `git.diff` of `cwd` by its `scope`: `uncommitted`, or `branch` with an
/// optional `base`. The Last Turn scope is a checkpoint diff.
pub fn git_diff(cwd: &str, scope: &str, base: Option<&str>) -> Result<Operation, String> {
    let scope = match scope {
        "uncommitted" => DiffScope::Uncommitted,
        "branch" => DiffScope::Branch,
        "last_turn" => return Err("the last turn diff is a checkpoint diff".to_owned()),
        other => return Err(format!("unknown diff scope {other:?}")),
    };
    let base = base.map(str::trim).filter(|base| !base.is_empty());
    Operation::git_diff(cwd, scope, base).map_err(invalid)
}

/// A `git.commit` of `cwd`, of `paths` or of all changes.
pub fn git_commit(
    cwd: &str,
    message: &str,
    paths: Option<Vec<String>>,
) -> Result<Operation, String> {
    Operation::git_commit(cwd, message, paths).map_err(invalid)
}

/// A `git.push` of `cwd`.
pub fn git_push(cwd: &str) -> Result<Operation, String> {
    Operation::git_push(cwd).map_err(invalid)
}

/// A `pair.create` of a link that pairs a client app named `name`.
pub fn pair_create(name: &str) -> Result<Operation, String> {
    Operation::pair_create("client", name).map_err(invalid)
}

/// A `pair.revoke` of the peer `kind` and `name`.
pub fn pair_revoke(kind: &str, name: &str) -> Result<Operation, String> {
    Operation::pair_revoke(kind, name).map_err(invalid)
}

/// A `sessions.search` for `query`.
pub fn search(query: &str, limit: Option<u32>) -> Result<Operation, String> {
    Operation::sessions_search(query, None, limit.map(u64::from)).map_err(invalid)
}

/// A `set_model` of `session`, with the reasoning `effort` of the model or
/// the default of the provider.
pub fn set_model(session: &str, model: &str, effort: Option<&str>) -> Result<Operation, String> {
    Operation::set_model_with_effort(session, model, effort).map_err(invalid)
}

/// A `checkpoints.diff` of `session` from the turn `from` to `to`, or to the
/// work tree.
pub fn checkpoints_diff(session: &str, from: &str, to: Option<&str>) -> Result<Operation, String> {
    Operation::checkpoints_diff(session, from, to).map_err(invalid)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn custom_ops_and_answers_validate_name_and_json_object() {
        let params = r#"{"title":"milk","n":1.5}"#;
        let operation = custom("todo.add", params).unwrap();
        assert_eq!(operation.name(), "todo.add");
        assert_eq!(operation.params().encode(), r#"{"n":1.5,"title":"milk"}"#);
        assert_eq!(
            custom("todo.add", r#"{"title":"milk"}"#).unwrap().name(),
            "todo.add"
        );
        for (op, body, want) in [
            (
                "todo add",
                params,
                "the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'",
            ),
            ("todo.add", "[1]", "the params are not a JSON object"),
            (
                "subscribe",
                r#"{"session":"s"}"#,
                "a subscription does not go as a custom op",
            ),
        ] {
            assert_eq!(custom(op, body).unwrap_err(), want, "{op}");
        }

        assert_eq!(
            answer("s", "a", &serde_json::json!({"allow": true}))
                .unwrap()
                .name(),
            "answer"
        );
        assert_eq!(
            answer("s", "a", &serde_json::json!([1])).unwrap_err(),
            Invalid::AnswerNotObject.text()
        );
    }

    #[test]
    fn message_kinds_and_modes_map_to_core() {
        for (kind, want) in [
            ("prompt", "prompt"),
            ("steer", "steer"),
            ("follow_up", "follow_up"),
            ("aside", "session.aside"),
        ] {
            assert_eq!(message("s", "hi", kind).unwrap().name(), want, "{kind}");
        }
        assert_eq!(
            message("s", "  ", "handoff").unwrap(),
            Operation::session_handoff("s", None, None).unwrap()
        );
        assert_eq!(
            message("s", "goal", "handoff").unwrap(),
            Operation::session_handoff("s", Some("goal"), None).unwrap()
        );
        assert!(message("s", "hi", "shout").unwrap_err().contains("shout"));

        assert_eq!(
            modes(Some("auto_accept_edits"), Some("plan")).unwrap(),
            (
                Some(PermissionMode::AutoAcceptEdits),
                Some(InteractionMode::Plan)
            )
        );
        assert_eq!(
            modes(None, Some("build")).unwrap(),
            (None, Some(InteractionMode::Default))
        );
        assert!(modes(Some("yolo"), None).is_err());
        assert!(modes(None, Some("dream")).is_err());
    }

    #[test]
    fn start_handles_worktree_base_and_blank_cwd() {
        let branch = worktree_branch(42);
        assert_eq!(
            start(
                Some("/r"),
                Some(""),
                true,
                Some(" "),
                &branch,
                (None, None),
                None
            )
            .unwrap(),
            Operation::start_worktree(
                "/r",
                None,
                NewWorktree {
                    branch: "thread-42".into(),
                    base: None,
                    start_from_origin: false,
                }
            )
            .unwrap()
        );
        assert_eq!(
            start(
                Some("/r"),
                Some("a/b"),
                false,
                Some("main"),
                &branch,
                (None, None),
                None
            )
            .unwrap(),
            Operation::start(Some("/r"), Some("a/b")).unwrap()
        );
        assert_eq!(
            start(
                Some("/repo "),
                None,
                false,
                None,
                &branch,
                (None, None),
                None
            )
            .unwrap(),
            Operation::start(Some("/repo "), None).unwrap()
        );
        assert_eq!(
            start(None, None, false, None, &branch, (None, None), None).unwrap(),
            Operation::start(None, None).unwrap()
        );
        assert_eq!(
            start(Some(" "), None, false, None, &branch, (None, None), None).unwrap(),
            Operation::start(None, None).unwrap()
        );
        assert!(start(None, None, true, None, &branch, (None, None), None).is_err());
        assert!(start(Some(" "), None, true, None, &branch, (None, None), None).is_err());
    }

    #[test]
    fn organize_diff_and_search_validate_arguments() {
        assert_eq!(organize("snooze", Some(9)).unwrap(), Organize::Snooze(9));
        assert!(organize("snooze", None).is_err());
        assert_eq!(
            organize("mark_read", None).unwrap(),
            Organize::MarkRead(None)
        );
        assert!(organize("delete", None).is_err());

        assert_eq!(
            git_diff("/r", "uncommitted", Some(" ")).unwrap().name(),
            "git.diff"
        );
        assert_eq!(
            git_diff("/r", "uncommitted", Some("main")).unwrap_err(),
            Invalid::Base.text()
        );
        assert!(git_diff("/r", "branch", Some("main")).is_ok());
        assert!(git_diff("/r", "last_turn", None).is_err());

        assert!(search("auth race", Some(20)).is_ok());
        assert_eq!(
            search("auth", Some(0)).unwrap_err(),
            Invalid::SearchLimit.text()
        );
    }
}
