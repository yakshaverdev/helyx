//! The inbox triage of the left column (`docs/features/hub.md`, "Inbox"):
//! the two sections of the feed, the badges and the actions of a row, the
//! `session.organize` of an action with its undo, and the worktree of a row
//! for its card badges. The module holds no GPUI, so a test needs no window.

use crate::input::Press;
use helyx_client_core::frame::Worktree;
use helyx_client_core::operation::{Operation, Organize};
use helyx_client_core::records::{InboxState, Record, Status};
use helyx_client_core::undo::UndoStack;
use std::collections::HashMap;
use std::time::Instant;

/// The rows of the feed in two sections: the active rows, pinned first, and
/// the settled or archived rows. Each section keeps the order of the feed.
pub fn sections(rows: &[Record]) -> (Vec<&Record>, Vec<&Record>) {
    let (mut active, done): (Vec<&Record>, Vec<&Record>) = (rows.iter())
        .partition(|row| !matches!(row.inbox.state, InboxState::Settled | InboxState::Archived));
    // A stable sort: the feed order stays within the pinned and the others.
    active.sort_by_key(|row| !row.inbox.pinned);
    (active, done)
}

/// The badges of a row: `unread`, `pinned`, and `waiting` or `working`.
pub fn badges(record: &Record) -> Vec<&'static str> {
    let mut badges = vec![];
    if record.inbox.unread {
        badges.push("unread");
    }
    if record.inbox.pinned {
        badges.push("pinned");
    }
    match record.status {
        Status::Waiting => badges.push("waiting"),
        Status::Running => badges.push("working"),
        Status::Idle | Status::Stopped => {}
    }
    badges
}

/// The triage actions of a row, with their labels: pin or unpin, settle and
/// archive while the row is open, and reopen once it is settled or archived.
pub fn actions(record: &Record) -> Vec<(&'static str, Organize)> {
    let settled = record.inbox.settled_at.is_some();
    let archived = record.archived;
    let mut actions = vec![match record.inbox.pinned {
        true => ("unpin", Organize::Unpin),
        false => ("pin", Organize::Pin),
    }];
    if !settled && !archived {
        actions.push(("settle", Organize::Settle));
    }
    if !archived {
        actions.push(("archive", Organize::Archive));
    }
    if settled || archived {
        actions.push(("reopen", Organize::Reopen));
    }
    actions
}

/// The `session.organize` of `action` on `record`, the record before it,
/// noted in `undo` at `now` so `Mod+Z` within `UNDO_WINDOW` sends its
/// inverse.
pub fn organize(
    undo: &mut UndoStack,
    record: &Record,
    action: Organize,
    now: Instant,
) -> Operation {
    undo.push(record, action, now);
    Operation::session_organize(&record.session, action)
}

/// Whether `press` is the undo of a triage: Cmd+Z, or Ctrl+Z.
pub fn undo_key(press: Press<'_>) -> bool {
    (press.platform || press.control) && !press.shift && press.key == "z"
}

/// The worktree that holds `cwd`: the one of the longest path that is `cwd`
/// or a folder above it.
pub fn worktree_of<'a>(cwd: &str, worktrees: &'a [Worktree]) -> Option<&'a Worktree> {
    (worktrees.iter())
        .filter(|worktree| {
            cwd.strip_prefix(worktree.path.as_str())
                .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
        })
        .max_by_key(|worktree| worktree.path.len())
}

/// The folders of `rows` whose worktrees are due: a folder that `asked` does
/// not hold, or one with a row active since it was asked. `asked` takes the
/// time of each folder that is due.
pub fn worktrees_due(rows: &[Record], asked: &mut HashMap<String, u64>) -> Vec<String> {
    let mut due = vec![];
    for row in rows {
        let at = row.active_at.max(row.updated_at);
        if asked.get(&row.cwd).is_some_and(|asked_at| *asked_at >= at) {
            continue;
        }
        asked.insert(row.cwd.clone(), at);
        if !due.contains(&row.cwd) {
            due.push(row.cwd.clone());
        }
    }
    due
}

#[cfg(test)]
mod tests {
    use super::*;
    use helyx_client_core::records::{User, Visibility};
    use helyx_client_core::undo::UNDO_WINDOW;

    fn record(session: &str, status: Status) -> Record {
        Record {
            session: session.into(),
            owner: User {
                id: "u1".into(),
                name: "ada".into(),
            },
            project: None,
            title: session.into(),
            labels: vec![],
            visibility: Visibility::Private,
            archived: false,
            created_at: 1,
            updated_at: 1,
            cwd: "/r".into(),
            model: "fake/echo".into(),
            prompt: String::new(),
            active_at: 1,
            parent: None,
            status,
            inbox: Default::default(),
        }
    }

    fn worktree(path: &str) -> Worktree {
        Worktree {
            path: path.into(),
            branch: None,
            head: None,
            dirty: 0,
            ahead: None,
            behind: None,
        }
    }

    fn names(rows: &[&Record]) -> Vec<String> {
        rows.iter().map(|row| row.session.clone()).collect()
    }

    #[test]
    fn the_sections_put_pinned_rows_first_and_settled_rows_last() {
        let a = record("a", Status::Idle);
        let mut b = record("b", Status::Idle);
        b.inbox.pinned = true;
        let mut c = record("c", Status::Idle);
        c.inbox.state = InboxState::Settled;
        let mut d = record("d", Status::Stopped);
        d.inbox.state = InboxState::Archived;
        let e = record("e", Status::Running);
        let rows = [a, b, c, d, e];
        let (active, done) = sections(&rows);
        assert_eq!(names(&active), ["b", "a", "e"]);
        assert_eq!(names(&done), ["c", "d"]);
    }

    #[test]
    fn the_badges_of_a_row() {
        let mut row = record("a", Status::Waiting);
        row.inbox.unread = true;
        row.inbox.pinned = true;
        assert_eq!(badges(&row), ["unread", "pinned", "waiting"]);
        assert_eq!(badges(&record("b", Status::Running)), ["working"]);
        assert!(badges(&record("c", Status::Idle)).is_empty());
    }

    #[test]
    fn the_actions_follow_the_triage_of_the_row() {
        let open = record("a", Status::Idle);
        let labels = |row: &Record| actions(row).iter().map(|(l, _)| *l).collect::<Vec<_>>();
        assert_eq!(labels(&open), ["pin", "settle", "archive"]);
        let mut settled = open.clone();
        settled.inbox.settled_at = Some(5);
        settled.inbox.pinned = true;
        assert_eq!(labels(&settled), ["unpin", "archive", "reopen"]);
        let mut archived = open.clone();
        archived.archived = true;
        assert_eq!(labels(&archived), ["pin", "reopen"]);
    }

    #[test]
    fn an_action_is_undone_within_the_window() {
        let row = record("a", Status::Idle);
        let mut undo = UndoStack::new();
        let now = Instant::now();
        let sent = organize(&mut undo, &row, Organize::Settle, now);
        assert_eq!(sent, Operation::session_organize("a", Organize::Settle));
        assert_eq!(
            undo.undo(now + UNDO_WINDOW),
            Some(Operation::session_organize("a", Organize::Reopen))
        );
        assert_eq!(undo.undo(now), None);

        organize(&mut undo, &row, Organize::Pin, now);
        assert_eq!(undo.undo(now + UNDO_WINDOW * 2), None);
    }

    #[test]
    fn cmd_z_and_ctrl_z_are_the_undo() {
        let press = |platform, control, shift| Press {
            key: "z",
            shift,
            alt: false,
            platform,
            control,
            text: None,
        };
        assert!(undo_key(press(true, false, false)));
        assert!(undo_key(press(false, true, false)));
        assert!(!undo_key(press(true, false, true)));
        assert!(!undo_key(press(false, false, false)));
    }

    #[test]
    fn the_worktree_of_a_folder_is_the_longest_that_holds_it() {
        let worktrees = [worktree("/r"), worktree("/r/w/one"), worktree("/r/w/on")];
        let path = |cwd| worktree_of(cwd, &worktrees).map(|w| w.path.as_str());
        assert_eq!(path("/r/w/one/lib"), Some("/r/w/one"));
        assert_eq!(path("/r/w/one"), Some("/r/w/one"));
        assert_eq!(path("/r/src"), Some("/r"));
        assert_eq!(path("/other"), None);
    }

    #[test]
    fn the_worktrees_of_a_folder_are_due_once_per_activity() {
        let mut asked = HashMap::new();
        let mut one = record("a", Status::Idle);
        let two = record("b", Status::Idle);
        assert_eq!(
            worktrees_due(&[one.clone(), two.clone()], &mut asked),
            ["/r"]
        );
        assert!(worktrees_due(&[one.clone()], &mut asked).is_empty());
        one.active_at = 9;
        assert_eq!(worktrees_due(&[one], &mut asked), ["/r"]);
    }
}
