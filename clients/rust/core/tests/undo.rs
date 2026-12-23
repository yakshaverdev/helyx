//! The undo of a sidebar triage (`undo`): the inverse of each action from
//! the record before it, and the window of 5 seconds.

use helyx_client_core::operation::{Operation, Organize};
use helyx_client_core::records::{Inbox, Record, Status, User, Visibility};
use helyx_client_core::undo::{UNDO_WINDOW, UndoStack, inverse};
use std::time::{Duration, Instant};

fn record(archived: bool, edit: impl FnOnce(&mut Inbox)) -> Record {
    let mut inbox = Inbox::default();
    edit(&mut inbox);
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
        cwd: Some("/r".into()),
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
    use Organize::{Archive, MarkRead, Pin, Reopen, Settle, Snooze, Unpin, Unsnooze};

    let plain = record(false, |_: &mut Inbox| {});
    let pinned = record(false, |i: &mut Inbox| i.pinned = true);
    let snoozed = record(false, |i: &mut Inbox| i.snoozed_until = Some(500));
    let settled = record(false, |i: &mut Inbox| i.settled_at = Some(10));
    let archived = record(true, |i: &mut Inbox| i.archived_at = Some(10));

    for (label, before, action, expected) in [
        ("pin plain", &plain, Pin, Some(Unpin)),
        ("pin pinned", &pinned, Pin, None),
        ("unpin pinned", &pinned, Unpin, Some(Pin)),
        ("unpin plain", &plain, Unpin, None),
        ("snooze plain", &plain, Snooze(900), Some(Unsnooze)),
        ("resnooze", &snoozed, Snooze(900), Some(Snooze(500))),
        ("unsnooze snoozed", &snoozed, Unsnooze, Some(Snooze(500))),
        ("unsnooze plain", &plain, Unsnooze, None),
        ("settle plain", &plain, Settle, Some(Reopen)),
        ("settle settled", &settled, Settle, None),
        ("reopen settled", &settled, Reopen, Some(Settle)),
        ("archive plain", &plain, Archive, Some(Reopen)),
        ("archive archived", &archived, Archive, None),
        ("reopen archived", &archived, Reopen, Some(Archive)),
        ("reopen plain", &plain, Reopen, None),
        ("mark read", &plain, MarkRead(Some(3)), None),
    ] {
        assert_eq!(inverse(before, action), expected, "{label}");
    }
}

#[test]
fn undo_stack_lifo_and_window_expiry() {
    let now = Instant::now();
    let mut stack = UndoStack::new();
    let plain = record(false, |_: &mut Inbox| {});

    assert!(!stack.can_undo(now));
    assert!(stack.push(&plain, Organize::Pin, now));
    assert!(stack.push(&plain, Organize::Settle, now + Duration::from_secs(1)));
    assert!(!stack.push(&plain, Organize::MarkRead(None), now));

    let later = now + Duration::from_secs(2);
    assert!(stack.can_undo(later));
    for (step, expected) in [
        (
            "newest (settle)",
            Some(Operation::session_organize("s1", Organize::Reopen)),
        ),
        (
            "older (pin)",
            Some(Operation::session_organize("s1", Organize::Unpin)),
        ),
        ("empty", None),
    ] {
        assert_eq!(stack.undo(later), expected, "{step}");
    }

    assert!(stack.push(&plain, Organize::Archive, later));
    let past = later + UNDO_WINDOW + Duration::from_millis(1);
    assert!(!stack.can_undo(past));
    assert_eq!(stack.undo(past), None);
}
