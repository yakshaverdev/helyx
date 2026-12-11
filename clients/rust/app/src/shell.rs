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
//! card, a worktree for a new session, the model and the modes of the
//! composer, and the Diff & Git drawer.

use crate::composer::Text;
use helyx_client_core::frame::{Provider, Worktree};
use helyx_client_core::operation::{
    InteractionMode, MAX_BASE_BYTES, NewWorktree, Operation, PermissionMode,
};
use std::collections::HashMap;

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

/// The values of the options of a new session, by id: each one a text that
/// the keys edit, of at most `MAX_BASE_BYTES`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct NewSession {
    values: Vec<(&'static str, Text)>,
}

impl NewSession {
    pub fn set(&mut self, id: &'static str, value: &str) {
        self.text(id).set(value);
    }
    pub fn get(&self, id: &str) -> &str {
        (self.values.iter())
            .find(|(key, _)| *key == id)
            .map_or("", |(_, value)| value.text())
    }
    pub fn on(&self, id: &str) -> bool {
        self.get(id) == "on"
    }
    /// Turns the toggle `id` on or off.
    pub fn toggle(&mut self, id: &'static str) {
        let value = if self.on(id) { "" } else { "on" };
        self.set(id, value);
    }

    /// The text of the option `id`, for the keys to edit.
    pub fn text(&mut self, id: &'static str) -> &mut Text {
        let at = match self.values.iter().position(|(key, _)| *key == id) {
            Some(at) => at,
            None => {
                self.values.push((id, Text::bounded(MAX_BASE_BYTES)));
                self.values.len() - 1
            }
        };
        &mut self.values[at].1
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

/// The id of the model control of the composer.
pub const MODEL: &str = "model";
/// The id of the permission mode control of the composer.
pub const PERMISSION: &str = "permission";
/// The id of the plan mode control of the composer.
pub const INTERACTION: &str = "interaction";

/// The permission modes in the order of a click, with their labels; the
/// first is the default of the server.
const PERMISSIONS: [(PermissionMode, &str); 4] = [
    (PermissionMode::FullAccess, "Full access"),
    (PermissionMode::Auto, "Auto"),
    (PermissionMode::AutoAcceptEdits, "Auto-accept edits"),
    (PermissionMode::Supervised, "Supervised"),
];
/// The interaction modes in the order of a click; the first is the default.
const INTERACTIONS: [(InteractionMode, &str); 2] = [
    (InteractionMode::Default, "Default"),
    (InteractionMode::Plan, "Plan"),
];

/// The labels of the choices of a mode control.
fn labels<T>(modes: &[(T, &str)]) -> Vec<String> {
    modes.iter().map(|(_, label)| (*label).to_owned()).collect()
}

/// The slots of a coding agent. `models` are the model refs of the
/// composer, `model` the one of the followed `session`. The server does not
/// send the modes of a session, so `modes` holds the ones that this window
/// set, by session index into `PERMISSIONS` and `INTERACTIONS`; a session
/// with none has the defaults of the server.
#[derive(Debug, Clone, Default)]
pub struct Coding {
    pub models: Vec<String>,
    pub model: Option<String>,
    pub session: Option<String>,
    modes: HashMap<String, (usize, usize)>,
}

/// The model refs of the available providers, as `<provider>/<model>`.
pub fn models_of(providers: &[Provider]) -> Vec<String> {
    (providers.iter())
        .filter(|provider| provider.available)
        .flat_map(|provider| {
            (provider.models.iter()).map(move |model| format!("{}/{model}", provider.id))
        })
        .collect()
}

impl Coding {
    /// The followed session and its model, which the composer controls act
    /// on.
    pub fn follow(&mut self, session: Option<&str>, model: Option<&str>) {
        self.session = session.map(str::to_owned);
        self.model = model.map(str::to_owned);
    }

    /// The modes of the followed session, as indexes.
    fn modes(&self) -> (usize, usize) {
        (self.session.as_ref())
            .and_then(|session| self.modes.get(session).copied())
            .unwrap_or_default()
    }

    /// Sets `mode` as the permission of the followed session, as Helyx Code
    /// does for a thread that it starts, and the operation that sends it.
    /// None with no session.
    pub fn set_permission(&mut self, mode: PermissionMode) -> Option<Operation> {
        let session = self.session.clone()?;
        let at = PERMISSIONS.iter().position(|(m, _)| *m == mode)?;
        let (_, interaction) = self.modes();
        self.modes.insert(session.clone(), (at, interaction));
        Some(Operation::set_mode(&session, Some(mode), None))
    }

    /// A click on the control `id`: its next choice for the followed
    /// session, and the operation that sets it. None with no session, or
    /// with no other choice.
    pub fn choose(&mut self, id: &str) -> Option<Operation> {
        let session = self.session.clone()?;
        let (permission, interaction) = self.modes();
        match id {
            MODEL => {
                let at = (self.model.as_ref())
                    .and_then(|model| self.models.iter().position(|m| m == model))
                    .map_or(0, |at| (at + 1) % self.models.len());
                let model = self.models.get(at)?.clone();
                let operation = Operation::set_model(&session, &model).ok()?;
                self.model = Some(model);
                Some(operation)
            }
            PERMISSION => {
                let next = (permission + 1) % PERMISSIONS.len();
                self.modes.insert(session.clone(), (next, interaction));
                Some(Operation::set_mode(
                    &session,
                    Some(PERMISSIONS[next].0),
                    None,
                ))
            }
            INTERACTION => {
                let next = (interaction + 1) % INTERACTIONS.len();
                self.modes.insert(session.clone(), (permission, next));
                Some(Operation::set_mode(
                    &session,
                    None,
                    Some(INTERACTIONS[next].0),
                ))
            }
            _ => None,
        }
    }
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
        let mut controls = vec![];
        if !self.models.is_empty() {
            let selected =
                (self.model.as_ref()).and_then(|model| self.models.iter().position(|m| m == model));
            controls.push(Control {
                id: MODEL,
                label: "model",
                choices: self.models.clone(),
                selected,
            });
        }
        let (permission, interaction) = self.modes();
        controls.push(Control {
            id: PERMISSION,
            label: "permissions",
            choices: labels(&PERMISSIONS),
            selected: Some(permission),
        });
        controls.push(Control {
            id: INTERACTION,
            label: "mode",
            choices: labels(&INTERACTIONS),
            selected: Some(interaction),
        });
        controls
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
    fn a_set_permission_shows_in_the_composer_control() {
        let mut coding = Coding::default();
        assert!(
            coding
                .set_permission(PermissionMode::AutoAcceptEdits)
                .is_none()
        );
        coding.follow(Some("s1"), None);
        let operation = coding.set_permission(PermissionMode::AutoAcceptEdits);
        assert_eq!(
            operation,
            Some(Operation::set_mode(
                "s1",
                Some(PermissionMode::AutoAcceptEdits),
                None
            ))
        );
        let control = (coding.composer().into_iter())
            .find(|control| control.id == PERMISSION)
            .expect("a permission control");
        let selected = control.selected.expect("a choice");
        assert_eq!(control.choices[selected], "Auto-accept edits");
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
            ..Coding::default()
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
        let composer = shell.composer();
        assert_eq!(composer[0].selected, Some(1));
        assert_eq!(
            composer[1].choices[composer[1].selected.unwrap()],
            "Full access"
        );
        assert_eq!(
            composer[2].choices[composer[2].selected.unwrap()],
            "Default"
        );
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

    #[test]
    fn the_models_are_the_refs_of_the_available_providers() {
        let provider = |id: &str, available, models: &[&str]| Provider {
            id: id.into(),
            harness: false,
            available,
            models: models.iter().map(|m| (*m).to_owned()).collect(),
            model_info: vec![],
        };
        let providers = [
            provider("fake", true, &["echo", "other"]),
            provider("off", false, &["gone"]),
        ];
        assert_eq!(models_of(&providers), ["fake/echo", "fake/other"]);
    }

    #[test]
    fn a_click_cycles_a_control_of_the_followed_session() {
        let mut coding = Coding {
            models: vec!["fake/echo".into(), "fake/other".into()],
            ..Coding::default()
        };
        assert_eq!(coding.choose(MODEL), None);
        coding.follow(Some("s1"), Some("fake/other"));
        assert_eq!(
            coding.choose(MODEL),
            Some(Operation::set_model("s1", "fake/echo").unwrap())
        );
        assert_eq!(coding.model.as_deref(), Some("fake/echo"));

        let permissions = [
            PermissionMode::Auto,
            PermissionMode::AutoAcceptEdits,
            PermissionMode::Supervised,
            PermissionMode::FullAccess,
        ];
        for mode in permissions {
            assert_eq!(
                coding.choose(PERMISSION),
                Some(Operation::set_mode("s1", Some(mode), None))
            );
        }
        assert_eq!(
            coding.choose(INTERACTION),
            Some(Operation::set_mode("s1", None, Some(InteractionMode::Plan)))
        );
        coding.choose(PERMISSION);
        let selected = |coding: &Coding, at: usize| {
            let control = &coding.composer()[at];
            control.choices[control.selected.unwrap()].clone()
        };
        assert_eq!(selected(&coding, 1), "Auto");
        assert_eq!(selected(&coding, 2), "Plan");
        // Another session has the defaults of the server.
        coding.follow(Some("s2"), None);
        assert_eq!(selected(&coding, 1), "Full access");
        assert_eq!(selected(&coding, 2), "Default");
    }

    #[test]
    fn a_toggle_and_a_text_option() {
        let mut options = NewSession::default();
        options.toggle(WORKTREE);
        assert!(options.on(WORKTREE));
        options.text(BRANCH).insert("one");
        assert_eq!(options.get(BRANCH), "one");
        options.toggle(WORKTREE);
        assert_eq!(options.worktree(), None);
    }
}
