//! The Prompt Stash of the composer: Cmd+S puts the draft aside, and Cmd+S
//! on an empty composer brings the last draft back. Each session has its own
//! stack of drafts, and the stash is bounded: at most
//! `MAX_DRAFTS_PER_SESSION` drafts of each session, and at most
//! `MAX_SESSIONS` sessions, the oldest of which leaves first.
//!
//! This module holds no GPUI: it is compiled and tested on every platform.

use crate::composer::Text;

/// The most drafts that one session keeps; a new draft past it drops the
/// oldest draft of that session.
pub const MAX_DRAFTS_PER_SESSION: usize = 16;

/// The most sessions that the stash keeps; a new session past it drops the
/// session that stashed least recently.
pub const MAX_SESSIONS: usize = 32;

/// The toast of a stash.
pub const STASHED_TOAST: &str = "Draft stashed (Cmd+S to restore)";

/// The toast of a restore.
pub const RESTORED_TOAST: &str = "Draft restored";

/// The stashed drafts of each session, the most recent session last.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct PromptStash {
    sessions: Vec<(String, Vec<String>)>,
}

/// What Cmd+S did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Toggle {
    /// The composer text went to the stash, and the composer is empty.
    Stashed,
    /// The last draft came back into the empty composer.
    Restored,
    /// The composer is empty and the session has no draft.
    Nothing,
}

impl PromptStash {
    pub fn new() -> PromptStash {
        PromptStash::default()
    }

    /// Puts `text` on the stack of `session`. An empty or blank text is not
    /// kept, and gives `false`.
    pub fn stash(&mut self, session: &str, text: &str) -> bool {
        if text.trim().is_empty() {
            return false;
        }
        let drafts = match self.sessions.iter().position(|(key, _)| key == session) {
            Some(at) => {
                let entry = self.sessions.remove(at);
                self.sessions.push(entry);
                &mut self.sessions.last_mut().expect("just pushed").1
            }
            None => {
                if self.sessions.len() >= MAX_SESSIONS {
                    self.sessions.remove(0);
                }
                self.sessions.push((session.to_owned(), Vec::new()));
                &mut self.sessions.last_mut().expect("just pushed").1
            }
        };
        if drafts.len() >= MAX_DRAFTS_PER_SESSION {
            drafts.remove(0);
        }
        drafts.push(text.to_owned());
        true
    }

    /// Takes the last draft of `session`.
    pub fn pop(&mut self, session: &str) -> Option<String> {
        let at = self.sessions.iter().position(|(key, _)| key == session)?;
        let draft = self.sessions[at].1.pop();
        if self.sessions[at].1.is_empty() {
            self.sessions.remove(at);
        }
        draft
    }

    /// The last draft of `session`, which stays.
    pub fn peek(&self, session: &str) -> Option<&str> {
        self.drafts(session)
            .and_then(|drafts| drafts.last())
            .map(String::as_str)
    }

    /// The number of drafts of `session`.
    pub fn count(&self, session: &str) -> usize {
        self.drafts(session).map_or(0, Vec::len)
    }

    /// Cmd+S on `composer`: a text goes to the stash and the composer
    /// empties; an empty composer takes the last draft back.
    pub fn toggle(&mut self, session: &str, composer: &mut Text) -> Toggle {
        if !composer.is_empty() {
            return match self.stash(session, composer.text()) {
                true => {
                    composer.clear();
                    Toggle::Stashed
                }
                false => Toggle::Nothing,
            };
        }
        match self.pop(session) {
            Some(draft) => {
                composer.set(&draft);
                Toggle::Restored
            }
            None => Toggle::Nothing,
        }
    }

    fn drafts(&self, session: &str) -> Option<&Vec<String>> {
        (self.sessions.iter())
            .find(|(key, _)| key == session)
            .map(|(_, drafts)| drafts)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stash_and_pop_are_last_in_first_out_per_session() {
        let mut stash = PromptStash::new();
        assert!(stash.stash("a", "one"));
        assert!(stash.stash("a", "two"));
        assert!(stash.stash("b", "other"));
        assert_eq!(stash.count("a"), 2);
        assert_eq!(stash.peek("a"), Some("two"));
        assert_eq!(stash.pop("a").as_deref(), Some("two"));
        assert_eq!(stash.pop("a").as_deref(), Some("one"));
        assert_eq!(stash.pop("a"), None);
        assert_eq!(stash.count("a"), 0);
        assert_eq!(stash.peek("b"), Some("other"));
    }

    #[test]
    fn an_empty_or_blank_draft_is_not_kept() {
        let mut stash = PromptStash::new();
        assert!(!stash.stash("a", ""));
        assert!(!stash.stash("a", "  \n\t"));
        assert_eq!(stash.count("a"), 0);
    }

    #[test]
    fn a_session_keeps_at_most_its_bound_of_drafts() {
        let mut stash = PromptStash::new();
        for n in 0..MAX_DRAFTS_PER_SESSION + 3 {
            stash.stash("a", &format!("draft {n}"));
        }
        assert_eq!(stash.count("a"), MAX_DRAFTS_PER_SESSION);
        let mut last = None;
        while let Some(draft) = stash.pop("a") {
            last = Some(draft);
        }
        assert_eq!(last.as_deref(), Some("draft 3"));
    }

    #[test]
    fn the_least_recent_session_leaves_at_the_bound() {
        let mut stash = PromptStash::new();
        for n in 0..MAX_SESSIONS {
            stash.stash(&format!("s{n}"), "draft");
        }
        // A new stash on s0 makes it recent, so s1 is the oldest.
        stash.stash("s0", "again");
        stash.stash("new", "draft");
        assert_eq!(stash.count("s0"), 2);
        assert_eq!(stash.count("s1"), 0);
        assert_eq!(stash.count("new"), 1);
    }

    #[test]
    fn toggle_stashes_a_text_and_restores_into_an_empty_composer() {
        let mut stash = PromptStash::new();
        let mut composer = Text::default();
        assert_eq!(stash.toggle("a", &mut composer), Toggle::Nothing);
        composer.set("half a prompt");
        assert_eq!(stash.toggle("a", &mut composer), Toggle::Stashed);
        assert!(composer.is_empty());
        assert_eq!(stash.toggle("b", &mut composer), Toggle::Nothing);
        assert_eq!(stash.toggle("a", &mut composer), Toggle::Restored);
        assert_eq!(composer.text(), "half a prompt");
        assert_eq!(stash.count("a"), 0);
    }

    #[test]
    fn toggle_keeps_a_blank_composer() {
        let mut stash = PromptStash::new();
        let mut composer = Text::default();
        composer.set("   ");
        assert_eq!(stash.toggle("a", &mut composer), Toggle::Nothing);
        assert_eq!(composer.text(), "   ");
    }
}
