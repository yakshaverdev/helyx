//! The state of the chrome of Helyx Code (`docs/features/helyx-code-design.md`):
//! the lifecycle of the server as the window shows it, the overlay stack,
//! the responsive layout, the precedence of the keys that several surfaces
//! claim, the grouped tool calls of the transcript, the waiting-first inbox,
//! the command palette, and the first-run checks. The module holds no GPUI,
//! so each rule is tested on every platform.

use crate::triage;
use helyx_client_core::frame::{Provider, Worktree};
use helyx_client_core::operation::{Organize, PermissionMode};
use helyx_client_core::records::{InboxState, Record, Status};
use std::collections::HashSet;
use std::time::{Duration, Instant};

use crate::theme::{DRAWER_OVERLAY_BELOW, SIDEBAR_COLLAPSE_BELOW};

/// The line of the network layer once the server welcomed the window.
const CONNECTED: &str = "connected";
/// The line of the network layer before its first connection.
const CONNECTING: &str = "connecting";
/// The start of the line of a server that speaks another protocol.
const PROTOCOL: &str = "the server speaks protocol";
/// How long a retry shows `Starting` while the line stays the same: the
/// network layer tries again on its own pause, and may fail with the same
/// line.
pub const RETRY_GRACE: Duration = Duration::from_secs(4);

/// The state of the server, as the window draws it: a full-window state
/// until the first welcome, then the workspace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerState {
    Starting,
    Ready,
    Unavailable(String),
    ProtocolMismatch(String),
}

/// What the window learned of the server from the lines of the network
/// layer. Once the server welcomed the window, a lost connection is a notice
/// over the workspace, not a full-window state.
#[derive(Debug, Clone, Default)]
pub struct Lifecycle {
    ever_ready: bool,
    /// The line when the user asked to retry, and when: the window shows
    /// `Starting` until the network layer says something new, or for
    /// `RETRY_GRACE`.
    retried: Option<(String, Instant)>,
}

impl Lifecycle {
    /// The state of the window for the current `line` of the network layer
    /// at `now`.
    pub fn observe(&mut self, line: &str, now: Instant) -> ServerState {
        if line == CONNECTED {
            self.ever_ready = true;
            self.retried = None;
            return ServerState::Ready;
        }
        if line.starts_with(PROTOCOL) {
            return ServerState::ProtocolMismatch(line.to_owned());
        }
        if self.ever_ready {
            return ServerState::Ready;
        }
        let retrying = (self.retried.as_ref()).is_some_and(|(retried, at)| {
            retried == line && now.saturating_duration_since(*at) < RETRY_GRACE
        });
        if line == CONNECTING || retrying {
            return ServerState::Starting;
        }
        self.retried = None;
        ServerState::Unavailable(line.to_owned())
    }

    /// Whether the server welcomed the window once.
    pub fn ever_ready(&self) -> bool {
        self.ever_ready
    }

    /// The user asked to retry after `line`, at `now`.
    pub fn retry(&mut self, line: &str, now: Instant) {
        self.retried = Some((line.to_owned(), now));
    }
}

/// The notice over a ready workspace whose connection is lost, if it is.
pub fn connection_notice(line: &str) -> Option<&'static str> {
    if line == "reconnecting"
        || line.starts_with("could not connect")
        || line.starts_with("the server did not answer")
    {
        Some("Reconnecting to the Helyx server…")
    } else if line == "the connection ended" {
        Some("Disconnected from the Helyx server")
    } else {
        None
    }
}

/// The categories of the Settings view.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SettingsTab {
    #[default]
    Providers,
    Appearance,
    Worktrees,
    Voice,
    Remote,
    Keybindings,
}

impl SettingsTab {
    pub const ALL: [SettingsTab; 6] = [
        SettingsTab::Providers,
        SettingsTab::Appearance,
        SettingsTab::Worktrees,
        SettingsTab::Voice,
        SettingsTab::Remote,
        SettingsTab::Keybindings,
    ];

    pub fn label(self) -> &'static str {
        match self {
            SettingsTab::Providers => "Providers",
            SettingsTab::Appearance => "Appearance",
            SettingsTab::Worktrees => "Worktrees & Git",
            SettingsTab::Voice => "Voice",
            SettingsTab::Remote => "Remote & Pairing",
            SettingsTab::Keybindings => "Keybindings",
        }
    }
}

/// The modal over the window: at most one at a time.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Overlay {
    #[default]
    None,
    Palette {
        query: String,
        selected: usize,
    },
    Settings(SettingsTab),
}

impl Overlay {
    pub fn is_open(&self) -> bool {
        *self != Overlay::None
    }

    /// Opens the palette with an empty query; a second Cmd+K closes it.
    pub fn toggle_palette(&mut self) {
        *self = match self {
            Overlay::Palette { .. } => Overlay::None,
            _ => Overlay::Palette {
                query: String::new(),
                selected: 0,
            },
        };
    }

    /// Opens the Settings view on its last tab, or on `tab`.
    pub fn open_settings(&mut self, tab: Option<SettingsTab>) {
        let current = match self {
            Overlay::Settings(current) => *current,
            _ => SettingsTab::default(),
        };
        *self = Overlay::Settings(tab.unwrap_or(current));
    }

    pub fn close(&mut self) {
        *self = Overlay::None;
    }

    /// Types into the palette query; the selection goes back to the top.
    pub fn type_text(&mut self, text: &str) {
        if let Overlay::Palette { query, selected } = self {
            query.push_str(text);
            *selected = 0;
        }
    }

    pub fn backspace(&mut self) {
        if let Overlay::Palette { query, selected } = self {
            query.pop();
            *selected = 0;
        }
    }

    /// Moves the palette selection by `delta` within `count` entries,
    /// wrapping at both ends.
    pub fn move_selection(&mut self, delta: isize, count: usize) {
        if let Overlay::Palette { selected, .. } = self
            && count > 0
        {
            let count = count as isize;
            *selected = ((*selected as isize + delta).rem_euclid(count)) as usize;
        }
    }
}

/// Which side panes the window draws at its width.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Layout {
    pub sidebar_visible: bool,
    /// The drawer floats over the transcript instead of taking its room.
    pub drawer_overlay: bool,
}

/// The layout at `width`. `sidebar` is the choice of Cmd+B, when the user
/// made one; else the sidebar collapses below `SIDEBAR_COLLAPSE_BELOW`.
pub fn layout(width: f32, sidebar: Option<bool>) -> Layout {
    Layout {
        sidebar_visible: sidebar.unwrap_or(width >= SIDEBAR_COLLAPSE_BELOW),
        drawer_overlay: width < DRAWER_OVERLAY_BELOW,
    }
}

/// The choice of Cmd+B: the opposite of what the window shows now.
pub fn toggle_sidebar(width: f32, sidebar: Option<bool>) -> Option<bool> {
    Some(!layout(width, sidebar).sidebar_visible)
}

/// What the window has focused when Esc comes.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct EscContext {
    pub overlay: bool,
    /// A field of the drawer: the diff filter, a comment, or the message.
    pub drawer_field: bool,
    /// The find bar of the transcript.
    pub find: bool,
    /// A field that is not the composer: the folder, the model, an option.
    pub field: bool,
    pub running: bool,
}

/// What Esc does, in the order of the spec.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Esc {
    CloseOverlay,
    CloseDrawerField,
    CloseFind,
    BlurField,
    Interrupt,
    /// The input takes it: an open ask, say.
    Pass,
}

/// Esc closes the topmost overlay, then leaves a focused field, then
/// interrupts the running turn. Closing a modal never answers an ask.
pub fn esc(context: EscContext) -> Esc {
    match context {
        EscContext { overlay: true, .. } => Esc::CloseOverlay,
        EscContext {
            drawer_field: true, ..
        } => Esc::CloseDrawerField,
        EscContext { find: true, .. } => Esc::CloseFind,
        EscContext { field: true, .. } => Esc::BlurField,
        EscContext { running: true, .. } => Esc::Interrupt,
        _ => Esc::Pass,
    }
}

/// What Cmd+Z undoes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UndoTarget {
    /// The focused text field.
    Text,
    /// The last triage of the sidebar (`UndoStack`).
    Triage,
}

/// Cmd+Z edits the focused field while it holds text, else it undoes the
/// last triage of the sidebar.
pub fn undo_target(field_has_text: bool) -> UndoTarget {
    if field_has_text {
        UndoTarget::Text
    } else {
        UndoTarget::Triage
    }
}

/// What Cmd+F focuses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FindTarget {
    DiffFilter,
    Transcript,
}

pub fn find_target(drawer_open: bool, drawer_focused: bool) -> FindTarget {
    if drawer_open && drawer_focused {
        FindTarget::DiffFilter
    } else {
        FindTarget::Transcript
    }
}

/// The state of one tool call of the transcript.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolState {
    Running,
    Ok,
    Failed,
}

/// Consecutive tool calls, drawn as one summary row.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ToolGroup {
    pub states: Vec<ToolState>,
}

impl ToolGroup {
    /// The state of the group: running while any call runs, else failed
    /// when any call failed.
    pub fn state(&self) -> ToolState {
        if self.states.contains(&ToolState::Running) {
            ToolState::Running
        } else if self.states.contains(&ToolState::Failed) {
            ToolState::Failed
        } else {
            ToolState::Ok
        }
    }

    /// `Worked · 4 tools ✓`, `Working · 2 tools`, or `Worked · 3 tools · 1 ✕`.
    pub fn summary(&self) -> String {
        let count = self.states.len();
        let tools = if count == 1 { "tool" } else { "tools" };
        let failed = self.states.iter().filter(|s| **s == ToolState::Failed);
        match self.state() {
            ToolState::Running => format!("Working · {count} {tools}"),
            ToolState::Ok => format!("Worked · {count} {tools} ✓"),
            ToolState::Failed => format!("Worked · {count} {tools} · {} ✕", failed.count()),
        }
    }
}

/// The tool groups that the user expanded, by the transcript row of their
/// first call, which stays as the transcript grows.
#[derive(Debug, Clone, Default)]
pub struct Expanded(HashSet<usize>);

impl Expanded {
    pub fn toggle(&mut self, first_row: usize) {
        if !self.0.remove(&first_row) {
            self.0.insert(first_row);
        }
    }

    pub fn is_expanded(&self, first_row: usize) -> bool {
        self.0.contains(&first_row)
    }

    /// A new session starts collapsed.
    pub fn clear(&mut self) {
        self.0.clear();
    }
}

/// The sections of the inbox sidebar, in their order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Section {
    Waiting,
    Pinned,
    Inbox,
    Settled,
}

impl Section {
    pub fn label(self) -> &'static str {
        match self {
            Section::Waiting => "Waiting",
            Section::Pinned => "Pinned",
            Section::Inbox => "Inbox",
            Section::Settled => "Settled",
        }
    }
}

/// The rows of the feed by section, waiting first, each in the order of the
/// feed; an empty section is left out.
pub fn inbox_sections(rows: &[Record]) -> Vec<(Section, Vec<&Record>)> {
    let (mut waiting, mut pinned, mut inbox, mut settled) = (vec![], vec![], vec![], vec![]);
    for row in rows {
        if matches!(row.inbox.state, InboxState::Settled | InboxState::Archived) {
            settled.push(row);
        } else if row.status == Status::Waiting || row.inbox.state == InboxState::Waiting {
            waiting.push(row);
        } else if row.inbox.pinned {
            pinned.push(row);
        } else {
            inbox.push(row);
        }
    }
    [
        (Section::Waiting, waiting),
        (Section::Pinned, pinned),
        (Section::Inbox, inbox),
        (Section::Settled, settled),
    ]
    .into_iter()
    .filter(|(_, rows)| !rows.is_empty())
    .collect()
}

/// The line of the toast after a triage action.
pub fn triage_toast(action: Organize) -> String {
    let done = match action {
        Organize::Pin => "pinned",
        Organize::Unpin => "unpinned",
        Organize::Settle => "settled",
        Organize::Archive => "archived",
        Organize::Reopen => "reopened",
        Organize::Snooze(_) => "snoozed",
        Organize::Unsnooze => "unsnoozed",
        Organize::MarkRead(_) => "marked read",
    };
    format!("Thread {done} · Undo ⌘Z")
}

/// A time of a thread row: `now`, `5m`, `3h`, `2d`, from Unix seconds. A
/// time in milliseconds is read as one.
pub fn relative_time(now: u64, then: u64) -> String {
    let then = if then > 100_000_000_000 {
        then / 1_000
    } else {
        then
    };
    let ago = now.saturating_sub(then);
    match ago {
        0..60 => "now".into(),
        60..3_600 => format!("{}m", ago / 60),
        3_600..86_400 => format!("{}h", ago / 3_600),
        _ => format!("{}d", ago / 86_400),
    }
}

/// The permission mode of a thread that Helyx Code starts.
pub const DEFAULT_PERMISSION: PermissionMode = PermissionMode::AutoAcceptEdits;

/// Whether the providers of the server can run a turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Readiness {
    /// The `providers.list` reply has not come.
    Unknown,
    /// No provider is available: the Welcome view shows the setup cards.
    NoneReady,
    Ready(usize),
}

pub fn readiness(providers: &[Provider]) -> Readiness {
    if providers.is_empty() {
        return Readiness::Unknown;
    }
    match providers.iter().filter(|p| p.available).count() {
        0 => Readiness::NoneReady,
        ready => Readiness::Ready(ready),
    }
}

/// One setup card of the Welcome view with no ready provider.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Setup {
    pub name: &'static str,
    pub install: &'static str,
    pub auth: &'static str,
}

pub const SETUP: [Setup; 4] = [
    Setup {
        name: "Claude Code",
        install: "npm install -g @anthropic-ai/claude-code",
        auth: "claude",
    },
    Setup {
        name: "Codex",
        install: "npm install -g @openai/codex",
        auth: "codex login",
    },
    Setup {
        name: "OpenCode",
        install: "curl -fsSL https://opencode.ai/install | bash",
        auth: "opencode auth login",
    },
    Setup {
        name: "OpenAI API",
        install: "export OPENAI_API_KEY=sk-…",
        auth: "helyx serve",
    },
];

/// Why a new thread in `cwd` cannot take a worktree, if it cannot.
pub fn worktree_guard(cwd: &str, worktrees: &[Worktree]) -> Result<(), &'static str> {
    if cwd.is_empty() {
        return Err("Choose a project folder first");
    }
    match triage::worktree_of(cwd, worktrees) {
        Some(_) => Ok(()),
        None => Err("Worktrees need a Git repository"),
    }
}

/// The distinct folders of `cwds`, first seen first, at most `max`.
pub fn recent_folders<'a>(cwds: impl IntoIterator<Item = &'a str>, max: usize) -> Vec<String> {
    let mut folders: Vec<String> = vec![];
    for cwd in cwds {
        if folders.len() == max {
            break;
        }
        if !cwd.is_empty() && !folders.iter().any(|f| f == cwd) {
            folders.push(cwd.to_owned());
        }
    }
    folders
}

/// An app command of the palette and the menus.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppCommand {
    NewThread,
    NewWorktreeThread,
    OpenFolder,
    ToggleDrawer,
    ToggleSidebar,
    Settings,
    CycleTheme,
    Compact,
}

impl AppCommand {
    pub const ALL: [AppCommand; 8] = [
        AppCommand::NewThread,
        AppCommand::NewWorktreeThread,
        AppCommand::OpenFolder,
        AppCommand::ToggleDrawer,
        AppCommand::ToggleSidebar,
        AppCommand::Settings,
        AppCommand::CycleTheme,
        AppCommand::Compact,
    ];

    pub fn label(self) -> &'static str {
        match self {
            AppCommand::NewThread => "New Thread",
            AppCommand::NewWorktreeThread => "New Worktree Thread",
            AppCommand::OpenFolder => "Open Project Folder…",
            AppCommand::ToggleDrawer => "Open Diff & Git Drawer",
            AppCommand::ToggleSidebar => "Toggle Sidebar",
            AppCommand::Settings => "Settings",
            AppCommand::CycleTheme => "Toggle Theme",
            AppCommand::Compact => "Compact Session",
        }
    }

    pub fn keys(self) -> &'static str {
        match self {
            AppCommand::NewThread => "⌘N",
            AppCommand::NewWorktreeThread => "⇧⌘N",
            AppCommand::OpenFolder => "⌘O",
            AppCommand::ToggleDrawer => "⌘D",
            AppCommand::ToggleSidebar => "⌘B",
            AppCommand::Settings => "⌘,",
            AppCommand::CycleTheme | AppCommand::Compact => "",
        }
    }
}

/// One entry of the command palette.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaletteEntry {
    Command(AppCommand),
    Thread { session: String, title: String },
}

impl PaletteEntry {
    pub fn label(&self) -> &str {
        match self {
            PaletteEntry::Command(command) => command.label(),
            PaletteEntry::Thread { title, .. } => title,
        }
    }
}

/// The most threads that the palette lists.
const PALETTE_THREADS: usize = 50;

/// The entries of the palette for `query`: the commands, then the threads,
/// whose labels hold every word of the query, ignoring case.
pub fn palette_entries(query: &str, threads: &[(String, String)]) -> Vec<PaletteEntry> {
    let words: Vec<String> = query.split_whitespace().map(str::to_lowercase).collect();
    let matches = |label: &str| {
        let label = label.to_lowercase();
        words.iter().all(|word| label.contains(word.as_str()))
    };
    let commands = (AppCommand::ALL.into_iter())
        .filter(|command| matches(command.label()))
        .map(PaletteEntry::Command);
    let threads = (threads.iter())
        .filter(|(_, title)| matches(title))
        .take(PALETTE_THREADS)
        .map(|(session, title)| PaletteEntry::Thread {
            session: session.clone(),
            title: title.clone(),
        });
    commands.chain(threads).collect()
}

/// The shortcuts of the Keybindings settings.
pub const KEYBINDINGS: [(&str, &str); 14] = [
    ("Command Palette", "⌘K"),
    ("New Thread", "⌘N"),
    ("New Worktree Thread", "⇧⌘N"),
    ("Open Project Folder", "⌘O"),
    ("Settings", "⌘,"),
    ("Toggle Sidebar", "⌘B"),
    ("Diff & Git Drawer", "⌘D"),
    ("Find", "⌘F"),
    ("Undo Sidebar Action", "⌘Z"),
    ("Settle Thread", "⌘E"),
    ("Send / Steer", "↩"),
    ("New Line", "⇧↩"),
    ("Follow Up", "⌥↩"),
    ("Interrupt Turn", "Esc · ⌘."),
];

#[cfg(test)]
mod tests {
    use super::*;
    use helyx_client_core::records::{Inbox, User, Visibility};

    fn record(session: &str, status: Status, inbox: Inbox) -> Record {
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
            inbox,
        }
    }

    #[test]
    fn the_server_starts_then_is_ready() {
        let mut lifecycle = Lifecycle::default();
        let now = Instant::now();
        assert_eq!(lifecycle.observe("connecting", now), ServerState::Starting);
        assert_eq!(lifecycle.observe("connected", now), ServerState::Ready);
    }

    #[test]
    fn a_server_that_never_answered_is_unavailable_until_a_retry() {
        let mut lifecycle = Lifecycle::default();
        let now = Instant::now();
        let line = "could not connect to ws://127.0.0.1:1: refused";
        assert_eq!(
            lifecycle.observe(line, now),
            ServerState::Unavailable(line.into())
        );
        lifecycle.retry(line, now);
        assert_eq!(lifecycle.observe(line, now), ServerState::Starting);
        // The same failure after the grace shows again.
        assert_eq!(
            lifecycle.observe(line, now + RETRY_GRACE),
            ServerState::Unavailable(line.into())
        );
        lifecycle.retry(line, now);
        let again = "could not connect to ws://127.0.0.1:1: timed out";
        assert_eq!(
            lifecycle.observe(again, now),
            ServerState::Unavailable(again.into())
        );
    }

    #[test]
    fn a_lost_connection_after_the_welcome_keeps_the_workspace() {
        let mut lifecycle = Lifecycle::default();
        let now = Instant::now();
        lifecycle.observe("connected", now);
        assert_eq!(lifecycle.observe("reconnecting", now), ServerState::Ready);
        assert_eq!(
            connection_notice("reconnecting"),
            Some("Reconnecting to the Helyx server…")
        );
        assert_eq!(connection_notice("connected"), None);
    }

    #[test]
    fn another_protocol_is_a_mismatch_even_after_a_welcome() {
        let mut lifecycle = Lifecycle::default();
        let now = Instant::now();
        lifecycle.observe("connected", now);
        let line = "the server speaks protocol 9: update the app";
        assert_eq!(
            lifecycle.observe(line, now),
            ServerState::ProtocolMismatch(line.into())
        );
    }

    #[test]
    fn the_overlay_holds_one_modal() {
        let mut overlay = Overlay::default();
        assert!(!overlay.is_open());
        overlay.toggle_palette();
        overlay.type_text("new");
        assert_eq!(
            overlay,
            Overlay::Palette {
                query: "new".into(),
                selected: 0
            }
        );
        overlay.open_settings(Some(SettingsTab::Voice));
        assert_eq!(overlay, Overlay::Settings(SettingsTab::Voice));
        overlay.open_settings(None);
        assert_eq!(overlay, Overlay::Settings(SettingsTab::Voice));
        overlay.toggle_palette();
        overlay.toggle_palette();
        assert_eq!(overlay, Overlay::None);
    }

    #[test]
    fn the_palette_selection_wraps() {
        let mut overlay = Overlay::default();
        overlay.toggle_palette();
        overlay.move_selection(-1, 3);
        assert!(matches!(overlay, Overlay::Palette { selected: 2, .. }));
        overlay.move_selection(1, 3);
        assert!(matches!(overlay, Overlay::Palette { selected: 0, .. }));
        overlay.type_text("x");
        overlay.backspace();
        assert!(matches!(&overlay, Overlay::Palette { query, selected: 0 } if query.is_empty()));
    }

    #[test]
    fn the_layout_follows_the_width_and_the_choice_of_cmd_b() {
        assert_eq!(
            layout(1400., None),
            Layout {
                sidebar_visible: true,
                drawer_overlay: false
            }
        );
        assert_eq!(
            layout(1000., None),
            Layout {
                sidebar_visible: true,
                drawer_overlay: true
            }
        );
        assert!(!layout(800., None).sidebar_visible);
        assert!(layout(800., Some(true)).sidebar_visible);
        assert_eq!(toggle_sidebar(800., None), Some(true));
        assert_eq!(toggle_sidebar(1400., None), Some(false));
    }

    #[test]
    fn esc_closes_the_overlay_before_anything_else() {
        let all = EscContext {
            overlay: true,
            drawer_field: true,
            find: true,
            field: true,
            running: true,
        };
        assert_eq!(esc(all), Esc::CloseOverlay);
        let all = EscContext {
            overlay: false,
            ..all
        };
        assert_eq!(esc(all), Esc::CloseDrawerField);
        let all = EscContext {
            drawer_field: false,
            ..all
        };
        assert_eq!(esc(all), Esc::CloseFind);
        let all = EscContext { find: false, ..all };
        assert_eq!(esc(all), Esc::BlurField);
        let all = EscContext {
            field: false,
            ..all
        };
        assert_eq!(esc(all), Esc::Interrupt);
        assert_eq!(esc(EscContext::default()), Esc::Pass);
    }

    #[test]
    fn cmd_z_and_cmd_f_pick_their_target() {
        assert_eq!(undo_target(true), UndoTarget::Text);
        assert_eq!(undo_target(false), UndoTarget::Triage);
        assert_eq!(find_target(true, true), FindTarget::DiffFilter);
        assert_eq!(find_target(true, false), FindTarget::Transcript);
        assert_eq!(find_target(false, true), FindTarget::Transcript);
    }

    #[test]
    fn a_tool_group_sums_up_its_calls() {
        let group = |states: &[ToolState]| ToolGroup {
            states: states.to_vec(),
        };
        assert_eq!(group(&[ToolState::Ok; 4]).summary(), "Worked · 4 tools ✓");
        assert_eq!(group(&[ToolState::Ok]).summary(), "Worked · 1 tool ✓");
        assert_eq!(
            group(&[ToolState::Ok, ToolState::Failed, ToolState::Ok]).summary(),
            "Worked · 3 tools · 1 ✕"
        );
        let running = group(&[ToolState::Failed, ToolState::Running]);
        assert_eq!(running.state(), ToolState::Running);
        assert_eq!(running.summary(), "Working · 2 tools");
    }

    #[test]
    fn a_tool_group_expands_and_collapses() {
        let mut expanded = Expanded::default();
        assert!(!expanded.is_expanded(3));
        expanded.toggle(3);
        assert!(expanded.is_expanded(3));
        expanded.toggle(3);
        assert!(!expanded.is_expanded(3));
        expanded.toggle(4);
        expanded.clear();
        assert!(!expanded.is_expanded(4));
    }

    #[test]
    fn the_inbox_puts_waiting_first_and_settled_last() {
        let pinned = Inbox {
            pinned: true,
            ..Inbox::default()
        };
        let settled = Inbox {
            settled_at: Some(5),
            state: InboxState::Settled,
            ..Inbox::default()
        };
        let rows = vec![
            record("a", Status::Idle, Inbox::default()),
            record("b", Status::Idle, pinned.clone()),
            record("c", Status::Waiting, pinned),
            record("d", Status::Idle, settled),
            record("e", Status::Running, Inbox::default()),
        ];
        let sections: Vec<(Section, Vec<&str>)> = inbox_sections(&rows)
            .into_iter()
            .map(|(section, rows)| {
                (
                    section,
                    rows.iter().map(|row| row.session.as_str()).collect(),
                )
            })
            .collect();
        assert_eq!(
            sections,
            vec![
                (Section::Waiting, vec!["c"]),
                (Section::Pinned, vec!["b"]),
                (Section::Inbox, vec!["a", "e"]),
                (Section::Settled, vec!["d"]),
            ]
        );
    }

    #[test]
    fn an_empty_section_is_left_out() {
        let rows = vec![record("a", Status::Idle, Inbox::default())];
        let sections = inbox_sections(&rows);
        assert_eq!(sections.len(), 1);
        assert_eq!(sections[0].0, Section::Inbox);
        assert!(inbox_sections(&[]).is_empty());
    }

    #[test]
    fn readiness_waits_for_the_list_and_counts_the_available() {
        let provider = |id: &str, available| Provider {
            id: id.into(),
            harness: true,
            available,
            models: vec![],
            model_info: vec![],
        };
        assert_eq!(readiness(&[]), Readiness::Unknown);
        assert_eq!(
            readiness(&[provider("claude", false), provider("codex", false)]),
            Readiness::NoneReady
        );
        assert_eq!(
            readiness(&[provider("claude", true), provider("codex", false)]),
            Readiness::Ready(1)
        );
    }

    #[test]
    fn a_new_thread_defaults_to_auto_accept_edits() {
        assert_eq!(DEFAULT_PERMISSION, PermissionMode::AutoAcceptEdits);
    }

    #[test]
    fn the_worktree_toggle_needs_a_git_folder() {
        let worktree = Worktree {
            path: "/repo".into(),
            branch: Some("main".into()),
            head: None,
            dirty: 0,
            ahead: None,
            behind: None,
        };
        assert_eq!(
            worktree_guard("", std::slice::from_ref(&worktree)),
            Err("Choose a project folder first")
        );
        assert_eq!(
            worktree_guard("/tmp/notes", std::slice::from_ref(&worktree)),
            Err("Worktrees need a Git repository")
        );
        assert_eq!(worktree_guard("/repo/app", &[worktree]), Ok(()));
    }

    #[test]
    fn recent_folders_are_distinct_and_bounded() {
        let folders = recent_folders(["/a", "/b", "/a", "", "/c", "/d"], 3);
        assert_eq!(folders, vec!["/a", "/b", "/c"]);
    }

    #[test]
    fn the_toast_names_the_action() {
        assert_eq!(triage_toast(Organize::Settle), "Thread settled · Undo ⌘Z");
        assert_eq!(triage_toast(Organize::Pin), "Thread pinned · Undo ⌘Z");
    }

    #[test]
    fn relative_times_are_short() {
        assert_eq!(relative_time(100, 90), "now");
        assert_eq!(relative_time(1_000, 400), "10m");
        assert_eq!(relative_time(10_000, 2_800), "2h");
        assert_eq!(relative_time(300_000, 100_000), "2d");
        assert_eq!(relative_time(5, 10), "now");
        assert_eq!(relative_time(1_700_000_600, 1_700_000_000_000), "10m");
    }

    #[test]
    fn the_palette_filters_commands_and_threads() {
        let threads = vec![
            ("s1".to_owned(), "Fix the login bug".to_owned()),
            ("s2".to_owned(), "Write docs".to_owned()),
        ];
        assert_eq!(
            palette_entries("", &threads).len(),
            AppCommand::ALL.len() + 2
        );
        assert_eq!(
            palette_entries("LOGIN fix", &threads),
            vec![PaletteEntry::Thread {
                session: "s1".into(),
                title: "Fix the login bug".into()
            }]
        );
        assert_eq!(
            palette_entries("new thread", &threads),
            vec![
                PaletteEntry::Command(AppCommand::NewThread),
                PaletteEntry::Command(AppCommand::NewWorktreeThread)
            ]
        );
    }
}
