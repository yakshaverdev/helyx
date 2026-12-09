//! The undo of a sidebar triage (`undo`): the inverse of each action from
//! the record before it, and the window of 5 seconds.

use helyx_client_core::operation::{Operation, Organize};
use helyx_client_core::records::{Inbox, Record, Status, User, Visibility};
use helyx_client_core::undo::{UNDO_WINDOW, UndoStack, inverse};
use std::time::{Duration, Instant};

fn record(inbox: Inbox, archived: bool) -> Record {
    Record {
        session: "s1".into(),
        owner: User {
            id: "u1".into(),
            name: "ada".into(),
        },
        project: None,
        title: String::new(),
        labels: vec![],
        visibility: Visibility::Private,
        archived,
        created_at: 1,
        updated_at: 1,
        cwd: "/r".into(),
        model: "fake/echo".into(),
        prompt: String::new(),
        active_at: 1,
        parent: None,
        status: Status::Idle,
        inbox,
    }
}

#[test]
fn each_action_has_the_inverse_of_the_record_before_it() {
    let plain = record(Inbox::default(), false);
    let pinned = record(
        Inbox {
            pinned: true,
            ..Inbox::default()
        },
        false,
    );
    let snoozed = record(
        Inbox {
            snoozed_until: Some(500),
            ..Inbox::default()
        },
        false,
    );
    let settled = record(
        Inbox {
            settled_at: Some(10),
            ..Inbox::default()
        },
        false,
    );
    let archived = record(
        Inbox {
            archived_at: Some(10),
            ..Inbox::default()
        },
        true,
    );

    assert_eq!(inverse(&plain, Organize::Pin), Some(Organize::Unpin));
    assert_eq!(inverse(&pinned, Organize::Pin), None);
    assert_eq!(inverse(&pinned, Organize::Unpin), Some(Organize::Pin));
    assert_eq!(inverse(&plain, Organize::Unpin), None);
    assert_eq!(
        inverse(&plain, Organize::Snooze(900)),
        Some(Organize::Unsnooze)
    );
    assert_eq!(
        inverse(&snoozed, Organize::Snooze(900)),
        Some(Organize::Snooze(500))
    );
    assert_eq!(
        inverse(&snoozed, Organize::Unsnooze),
        Some(Organize::Snooze(500))
    );
    assert_eq!(inverse(&plain, Organize::Unsnooze), None);
    assert_eq!(inverse(&plain, Organize::Settle), Some(Organize::Reopen));
    assert_eq!(inverse(&settled, Organize::Settle), None);
    assert_eq!(inverse(&settled, Organize::Reopen), Some(Organize::Settle));
    assert_eq!(inverse(&plain, Organize::Archive), Some(Organize::Reopen));
    assert_eq!(inverse(&archived, Organize::Archive), None);
    assert_eq!(
        inverse(&archived, Organize::Reopen),
        Some(Organize::Archive)
    );
    assert_eq!(inverse(&plain, Organize::Reopen), None);
    assert_eq!(inverse(&plain, Organize::MarkRead(Some(3))), None);
}

#[test]
fn undo_sends_the_inverse_of_the_newest_action_in_the_window() {
    let now = Instant::now();
    let mut stack = UndoStack::new();
    let plain = record(Inbox::default(), false);

    assert!(!stack.can_undo(now));
    assert!(stack.push(&plain, Organize::Pin, now));
    assert!(stack.push(&plain, Organize::Settle, now + Duration::from_secs(1)));
    assert!(!stack.push(&plain, Organize::MarkRead(None), now));

    let later = now + Duration::from_secs(2);
    assert!(stack.can_undo(later));
    assert_eq!(
        stack.undo(later),
        Some(Operation::session_organize("s1", Organize::Reopen))
    );
    assert_eq!(
        stack.undo(later),
        Some(Operation::session_organize("s1", Organize::Unpin))
    );
    assert_eq!(stack.undo(later), None);
}

#[test]
fn an_action_past_the_window_cannot_be_undone() {
    let now = Instant::now();
    let mut stack = UndoStack::new();
    assert!(stack.push(&record(Inbox::default(), false), Organize::Archive, now));

    let past = now + UNDO_WINDOW + Duration::from_millis(1);
    assert!(!stack.can_undo(past));
    assert_eq!(stack.undo(past), None);
}
