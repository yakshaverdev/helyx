//! The undo of a sidebar triage (`docs/features/hub.md`, "Inbox"): each
//! `session.organize` that the host sends is noted with its inverse, taken
//! from the record as it was before, and `Mod+Z` within `UNDO_WINDOW` sends
//! the inverse of the newest one. It keeps no timer: the host passes the time.

use crate::operation::{Operation, Organize};
use crate::records::Record;
use std::time::{Duration, Instant};

/// How long an action stays undoable.
pub const UNDO_WINDOW: Duration = Duration::from_secs(5);

/// The actions that the stack keeps; an older one drops first.
const MAX_ENTRIES: usize = 32;

#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    session: String,
    inverse: Organize,
    at: Instant,
}

/// The undoable triage actions of a host, newest last.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct UndoStack {
    entries: Vec<Entry>,
}

impl UndoStack {
    pub fn new() -> UndoStack {
        UndoStack::default()
    }

    /// Notes `action` on `record`, the record before the action, at `now`.
    /// Gives whether the action can be undone: a mark read, or an action
    /// that changes nothing, cannot.
    pub fn push(&mut self, record: &Record, action: Organize, now: Instant) -> bool {
        self.expire(now);
        let Some(inverse) = inverse(record, action) else {
            return false;
        };
        if self.entries.len() == MAX_ENTRIES {
            self.entries.remove(0);
        }
        self.entries.push(Entry {
            session: record.session.clone(),
            inverse,
            at: now,
        });
        true
    }

    /// The operation that undoes the newest action of the window, which
    /// leaves the stack; none when the window holds no action.
    pub fn undo(&mut self, now: Instant) -> Option<Operation> {
        self.expire(now);
        let entry = self.entries.pop()?;
        Some(Operation::session_organize(&entry.session, entry.inverse))
    }

    /// Whether an action of the window can be undone at `now`.
    pub fn can_undo(&self, now: Instant) -> bool {
        self.entries
            .last()
            .is_some_and(|entry| now.duration_since(entry.at) <= UNDO_WINDOW)
    }

    fn expire(&mut self, now: Instant) {
        self.entries
            .retain(|entry| now.duration_since(entry.at) <= UNDO_WINDOW);
    }
}

/// The action that undoes `action` on `record`, the record before it. A
/// `Reopen` ends both a settle and an archive, so the undo of an archive
/// also ends a settle that the record had.
pub fn inverse(record: &Record, action: Organize) -> Option<Organize> {
    let inbox = &record.inbox;
    let archived = record.archived;
    let settled = inbox.settled_at.is_some();

    match action {
        Organize::Pin => (!inbox.pinned).then_some(Organize::Unpin),
        Organize::Unpin => inbox.pinned.then_some(Organize::Pin),
        Organize::Snooze(_) => Some(
            inbox
                .snoozed_until
                .map_or(Organize::Unsnooze, Organize::Snooze),
        ),
        Organize::Unsnooze => inbox.snoozed_until.map(Organize::Snooze),
        Organize::Settle => (!settled && !archived).then_some(Organize::Reopen),
        Organize::Archive => (!archived).then_some(Organize::Reopen),
        Organize::Reopen if archived => Some(Organize::Archive),
        Organize::Reopen if settled => Some(Organize::Settle),
        Organize::Reopen | Organize::MarkRead(_) => None,
    }
}
