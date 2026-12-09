//! The four extension slots of the bare shell (ADR 0015): a product adds to
//! the shell only through them, and the shell draws what they give. The
//! slots are data, so they test on every host; the window draws them on
//! macOS.
//!
//! 1. `card`: badges and actions of a session card.
//! 2. `new_session`: the options of a new session.
//! 3. `composer`: the controls of the composer bar.
//! 4. `drawer`: the tabs of the right-side drawer.
//!
//! `Coding` fills the four slots for a coding agent: the worktree of a
//! card, a worktree for a new session, the model of the composer, and the
//! Diff & Git drawer.

use helyx_client_core::frame::Worktree;
use helyx_client_core::operation::NewWorktree;

/// The tone of a badge.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    Dim,
    Ok,
    Warn,
}

/// A badge of a session card. `action` is the id that a click gives back to
/// the extension, when the badge is a control.
#[derive(Debug, Clone, PartialEq)]
pub struct Badge {
    pub text: String,
    pub tone: Tone,
    pub action: Option<&'static str>,
}

/// What a session card knows, for its badges.
#[derive(Debug, Clone, Copy, Default)]
pub struct Card<'a> {
    pub cwd: &'a str,
    /// The worktree that holds `cwd`, from `worktrees.list`.
    pub worktree: Option<&'a Worktree>,
}

/// An option of a new session: its value lives in `NewSession`, by `id`.
#[derive(Debug, Clone, PartialEq)]
pub enum SessionOption {
    Toggle {
        id: &'static str,
        label: &'static str,
    },
    Text {
        id: &'static str,
        label: &'static str,
        placeholder: &'static str,
        /// The id of the toggle that the field needs on.
        needs: Option<&'static str>,
    },
}

/// A control of the composer bar: one choice of a list.
#[derive(Debug, Clone, PartialEq)]
pub struct Control {
    pub id: &'static str,
    pub label: &'static str,
    pub choices: Vec<String>,
    pub selected: Option<usize>,
}

/// A tab of the right-side drawer.
#[derive(Debug, Clone, PartialEq)]
pub struct Tab {
    pub id: &'static str,
    pub title: &'static str,
}

/// An extension of the shell. Each slot gives nothing by default.
pub trait Slots {
    fn card(&self, _card: Card<'_>) -> Vec<Badge> {
        vec![]
    }
    fn new_session(&self) -> Vec<SessionOption> {
        vec![]
    }
    fn composer(&self) -> Vec<Control> {
        vec![]
    }
    fn drawer(&self) -> Vec<Tab> {
        vec![]
    }
}

/// The extensions of the shell, in order: each slot draws what all of them
/// give.
#[derive(Default)]
pub struct Shell {
    extensions: Vec<Box<dyn Slots>>,
}

impl Shell {
    pub fn new(extensions: Vec<Box<dyn Slots>>) -> Shell {
        Shell { extensions }
    }
    pub fn card(&self, card: Card<'_>) -> Vec<Badge> {
        self.extensions.iter().flat_map(|e| e.card(card)).collect()
    }
    pub fn new_session(&self) -> Vec<SessionOption> {
        self.extensions
            .iter()
            .flat_map(|e| e.new_session())
            .collect()
    }
    pub fn composer(&self) -> Vec<Control> {
        self.extensions.iter().flat_map(|e| e.composer()).collect()
    }
    pub fn drawer(&self) -> Vec<Tab> {
        self.extensions.iter().flat_map(|e| e.drawer()).collect()
    }
}

/// The values of the options of a new session, by id.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct NewSession {
    values: Vec<(&'static str, String)>,
}

impl NewSession {
    pub fn set(&mut self, id: &'static str, value: &str) {
        match self.values.iter_mut().find(|(key, _)| *key == id) {
            Some((_, old)) => *old = value.to_owned(),
            None => self.values.push((id, value.to_owned())),
        }
    }
    pub fn get(&self, id: &str) -> &str {
        (self.values.iter())
            .find(|(key, _)| *key == id)
            .map_or("", |(_, value)| value)
    }
    pub fn on(&self, id: &str) -> bool {
        self.get(id) == "on"
    }

    /// The worktree of the `start`, when its toggle is on; the core checks
    /// the branch and the base in `Operation::start_worktree`.
    pub fn worktree(&self) -> Option<NewWorktree> {
        self.on(WORKTREE).then(|| NewWorktree {
            branch: self.get(BRANCH).trim().to_owned(),
            base: Some(self.get(BASE).trim())
                .filter(|base| !base.is_empty())
                .map(str::to_owned),
            start_from_origin: self.get(BASE).trim().is_empty(),
        })
    }
}

const WORKTREE: &str = "worktree";
const BRANCH: &str = "branch";
const BASE: &str = "base";

/// The id of the Diff & Git tab.
pub const DIFF_TAB: &str = "diff";

/// The slots of a coding agent. `models` are the model refs of the
/// composer, `model` the chosen one.
#[derive(Debug, Clone, Default)]
pub struct Coding {
    pub models: Vec<String>,
    pub model: Option<String>,
}

impl Slots for Coding {
    fn card(&self, card: Card<'_>) -> Vec<Badge> {
        let Some(worktree) = card.worktree else {
            return vec![];
        };
        let mut badges = vec![Badge {
            text: worktree.branch.clone().unwrap_or_else(|| "detached".into()),
            tone: Tone::Dim,
            action: None,
        }];
        if worktree.dirty > 0 {
            badges.push(Badge {
                text: format!("{} changed", worktree.dirty),
                tone: Tone::Warn,
                action: Some(DIFF_TAB),
            });
        }
        badges
    }

    fn new_session(&self) -> Vec<SessionOption> {
        vec![
            SessionOption::Toggle {
                id: WORKTREE,
                label: "new worktree",
            },
            SessionOption::Text {
                id: BRANCH,
                label: "branch",
                placeholder: "helyx/<branch>",
                needs: Some(WORKTREE),
            },
            SessionOption::Text {
                id: BASE,
                label: "base",
                placeholder: "origin default branch",
                needs: Some(WORKTREE),
            },
        ]
    }

    fn composer(&self) -> Vec<Control> {
        if self.models.is_empty() {
            return vec![];
        }
        let selected =
            (self.model.as_ref()).and_then(|model| self.models.iter().position(|m| m == model));
        vec![Control {
            id: "model",
            label: "model",
            choices: self.models.clone(),
            selected,
        }]
    }

    fn drawer(&self) -> Vec<Tab> {
        vec![Tab {
            id: DIFF_TAB,
            title: "Diff & Git",
        }]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn worktree(dirty: u64) -> Worktree {
        Worktree {
            path: "/w/one".into(),
            branch: Some("helyx/one".into()),
            head: None,
            dirty,
            ahead: None,
            behind: None,
        }
    }

    #[test]
    fn a_bare_shell_has_empty_slots() {
        let shell = Shell::default();
        assert!(shell.card(Card::default()).is_empty());
        assert!(shell.new_session().is_empty());
        assert!(shell.composer().is_empty());
        assert!(shell.drawer().is_empty());
    }

    #[test]
    fn the_coding_slots_fill_the_four_slots() {
        let coding = Coding {
            models: vec!["fake/echo".into(), "fake/other".into()],
            model: Some("fake/other".into()),
        };
        let shell = Shell::new(vec![Box::new(coding)]);
        let clean = worktree(0);
        let card = Card {
            cwd: "/w/one",
            worktree: Some(&clean),
        };
        assert_eq!(shell.card(card).len(), 1);
        let dirty = worktree(3);
        let badges = shell.card(Card {
            worktree: Some(&dirty),
            ..card
        });
        assert_eq!(badges[1].text, "3 changed");
        assert_eq!(badges[1].action, Some(DIFF_TAB));
        assert_eq!(shell.new_session().len(), 3);
        assert_eq!(shell.composer()[0].selected, Some(1));
        assert_eq!(shell.drawer()[0].id, DIFF_TAB);
    }

    #[test]
    fn the_new_session_options_give_the_worktree() {
        let mut options = NewSession::default();
        assert_eq!(options.worktree(), None);
        options.set(WORKTREE, "on");
        options.set(BRANCH, " one ");
        assert_eq!(
            options.worktree(),
            Some(NewWorktree {
                branch: "one".into(),
                base: None,
                start_from_origin: true,
            })
        );
        options.set(BASE, "main");
        let worktree = options.worktree().unwrap();
        assert_eq!(worktree.base.as_deref(), Some("main"));
        assert!(!worktree.start_from_origin);
    }
}
