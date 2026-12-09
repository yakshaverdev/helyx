//! The window of Helyx Code on macOS (`docs/features/helyx-code-design.md`):
//! the unified titlebar and the native menus, the full-window states of the
//! server, the Welcome view of a new thread, the waiting-first inbox on the
//! left, the transcript and the floating composer of the followed thread,
//! the Diff & Git drawer, and the Settings and command palette overlays.
//!
//! The state of the chrome is `chrome`, the tokens are `theme`, and the input
//! of the keys is `input`; this file and its submodules draw them and turn
//! each click, key, and menu action into a call on them. The transcript rows
//! come from `transcript::rows`; the list draws only the rows in view. A UI
//! block draws by its model of `vocabulary` (`docs/features/ui-blocks.md`).

mod diff;
mod drawer;
mod palette;
mod settings;
mod sidebar;
mod titlebar;
mod transcript;
mod welcome;
mod widgets;

use gpui::{
    App, Application, Bounds, ClipboardItem, Context, FocusHandle, KeyBinding, KeyDownEvent,
    ListAlignment, ListState, Menu, MenuItem, MouseButton, OsAction, PathPromptOptions,
    PromptLevel, SystemMenuType, TitlebarOptions, Window, WindowAppearance, WindowBounds,
    WindowOptions, actions, div, point, prelude::*, px, rgb, size,
};
use helyx_client_core::attention::{Seen, attention};
use helyx_client_core::frame::{LiveSession, Provider, Reply, SavedSession, Worktree};
use helyx_client_core::json::Json;
use helyx_client_core::message::Ask;
use helyx_client_core::operation::{DiffScope, Operation, Organize};
use helyx_client_core::records::{Record, Status};
use helyx_client_core::undo::{UNDO_WINDOW, UndoStack};
use helyx_desktop::ask::Kind;
use helyx_desktop::chrome::{
    self, AppCommand, Esc, EscContext, Expanded, FindTarget, Lifecycle, Overlay, PaletteEntry,
    ServerState, UndoTarget,
};
use helyx_desktop::composer::{SendId, SendOutcome, Text, clean_paste};
use helyx_desktop::diff_drawer::{self, DiffDrawer, Field};
use helyx_desktop::input::{Focus, Input, Intent, Press};
use helyx_desktop::net::{self, Command, RequestLine, RequestState, Shared};
use helyx_desktop::notify;
use helyx_desktop::paste::{self, PasteOutcome};
use helyx_desktop::records::texts;
use helyx_desktop::settings::Server;
use helyx_desktop::shell::{Coding, SessionOption, Slots, models_of};
use helyx_desktop::stash::{self, PromptStash, Toggle};
use helyx_desktop::theme::{Palette, ThemeMode, UI_FONT};
use helyx_desktop::triage;
use std::collections::HashMap;
use std::sync::mpsc::{Sender, channel, sync_channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

actions!(
    helyx_code,
    [
        About,
        Quit,
        Hide,
        OpenSettings,
        NewThread,
        NewWorktreeThread,
        OpenFolder,
        Undo,
        CopyText,
        PasteText,
        Find,
        ToggleSidebar,
        ToggleDrawer,
        OpenPalette,
        CycleTheme,
        Interrupt,
        CompactSession,
        SettleThread,
        StashPrompt,
    ]
);

/// How often the window takes the changes of the network thread.
const REDRAW: Duration = Duration::from_millis(50);
/// The bound of the transcript find field.
const MAX_FIND_BYTES: usize = 256;

struct Desktop {
    shared: Arc<Mutex<Shared>>,
    commands: Sender<Command>,
    transcript: ListState,
    input: Input,
    /// The live row whose **stop** was clicked once, and when: a second click
    /// on the same row inside `STOP_CONFIRM` sends the stop. A click
    /// elsewhere clears it.
    armed: Option<(String, Instant)>,
    /// The number of the `stop` of a row whose outcome asks for a fresh live
    /// list on a server with no Hub: a stopped session leaves the live list,
    /// and that server sends no live list of its own. With a records feed the
    /// change comes as a record frame, and no list is asked again.
    stop_send: Option<SendId>,
    /// Whether a stop was answered `ok` and the live list of a server with no
    /// Hub is due again.
    live_due: bool,
    /// The facts of the state of the followed session that the last frame
    /// saw, from which a change posts a notification while the window is not
    /// active. The state itself holds the transcript, so it is not kept.
    seen: Option<Seen>,
    /// The window holds the keys, so the root takes every press.
    focus: FocusHandle,
    /// The right-side Diff & Git drawer of the followed folder, when open
    /// (Cmd+D).
    drawer: Option<DiffDrawer>,
    /// The sends of the drawer that wait for their outcome.
    drawer_sends: Vec<SendId>,
    /// The triage actions of the left column that Cmd+Z undoes.
    undo: UndoStack,
    /// The slots of the coding agent: the card badges, the worktree of a
    /// new session, and the model and the modes of the composer.
    coding: Coding,
    /// The folders whose worktrees were asked, and the activity then
    /// (`triage::worktrees_due`).
    worktrees_asked: HashMap<String, u64>,
    /// The theme that the user chose, and its palette for this frame.
    theme: ThemeMode,
    t: &'static Palette,
    lifecycle: Lifecycle,
    /// Where the server is, for the Remote & Pairing settings.
    server_label: String,
    overlay: Overlay,
    /// The choice of Cmd+B, once the user made one.
    sidebar: Option<bool>,
    /// The width of the window at the last frame.
    width: f32,
    expanded: Expanded,
    /// The sidebar row under the mouse, which shows its actions.
    hovered: Option<String>,
    /// The toast of the last triage action, and when it came.
    toast: Option<(String, Instant)>,
    /// A click on the toast undoes the last triage action: a toast of the
    /// stash only tells.
    toast_undo: bool,
    /// The drafts that Cmd+S put aside, by session.
    stash: PromptStash,
    show_settled: bool,
    /// The find field of the transcript while it is open.
    find: Option<Text>,
    find_focused: bool,
    /// The last click was in the drawer, so Cmd+F filters the diff.
    drawer_focused: bool,
    /// The Welcome view of a new thread is up, over the followed thread.
    composing: bool,
    /// A start is on its way: the session that the window followed when it
    /// went. The next followed session is the new thread.
    starting: Option<Option<String>>,
    /// The composer text goes as the first prompt of the new thread.
    first_prompt: bool,
    /// The count and the size of the last item of the transcript list, and
    /// the query of its find bar.
    transcript_sig: (usize, usize, String),
    /// The failed request whose notice the user closed.
    dismissed_request: Option<String>,
    /// The folder field whose worktrees were asked last.
    asked_cwd: Option<String>,
}

/// Opens the window and runs the network thread. `server` is the first
/// server, which the start read; with a `folder`, each later connection reads
/// it again, so a restarted server is found (`settings::source`). Without one,
/// the same server serves each connection. `store` saves the state of a
/// pairing at its `welcome`.
pub fn run(folder: Option<std::path::PathBuf>, server: Server, store: Option<Arc<dyn net::Store>>) {
    let shared = Arc::new(Mutex::new(Shared::new()));
    let (commands, receive) = channel();
    // One slot: a change that finds it full is in the next redraw anyway.
    let (changed, changes) = sync_channel::<()>(1);
    let thread_shared = shared.clone();
    let server_label = server.url();
    let notify = {
        let changed = changed.clone();
        move || {
            let _ = changed.try_send(());
        }
    };
    let network = std::thread::spawn(move || {
        let fixed = server.clone();
        let source: Box<helyx_desktop::net::Source> = match folder {
            Some(folder) => {
                let first = Mutex::new(Some(server));
                let again = helyx_desktop::settings::source(&folder);
                Box::new(move || match first.lock().unwrap().take() {
                    Some(server) => Ok(server),
                    None => again(),
                })
            }
            None => Box::new(move || Ok(fixed.clone())),
        };
        match store {
            Some(store) => net::run(
                source.as_ref(),
                Some(store.as_ref()),
                &thread_shared,
                &receive,
                &notify,
            ),
            None => net::run(source.as_ref(), None, &thread_shared, &receive, &notify),
        }
    });
    // A pairing that cannot save its state stops the app with its line: the
    // link is used at the server, and only a new link pairs again.
    std::thread::spawn(move || {
        let Ok(line) = network.join() else {
            return;
        };
        if line.starts_with("the link is used") {
            eprintln!("helyx-desktop: {line}");
            std::process::exit(1);
        }
    });
    Application::new().run(move |cx: &mut App| {
        cx.on_action(|_: &Quit, cx| cx.quit());
        cx.on_action(|_: &Hide, cx| cx.hide());
        cx.bind_keys(key_bindings());
        cx.set_menus(menus());
        let bounds = Bounds::centered(None, size(px(1280.), px(820.)), cx);
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            titlebar: Some(TitlebarOptions {
                title: Some("Helyx Code".into()),
                appears_transparent: true,
                traffic_light_position: Some(point(px(14.), px(12.))),
            }),
            window_min_size: Some(size(px(720.), px(480.))),
            ..Default::default()
        };
        cx.open_window(options, |window, cx| {
            let focus = cx.focus_handle();
            let theme = ThemeMode::default();
            let t = theme.palette(is_dark(window.appearance()));
            let view = cx.new(|cx| {
                cx.observe_window_appearance(window, |_: &mut Desktop, _, cx| cx.notify())
                    .detach();
                cx.spawn(async move |this, cx| {
                    loop {
                        cx.background_executor().timer(REDRAW).await;
                        let changed = changes.try_iter().count() > 0;
                        if this
                            .update(cx, |view: &mut Desktop, cx| view.tick(changed, cx))
                            .is_err()
                        {
                            break;
                        }
                    }
                })
                .detach();
                Desktop {
                    shared,
                    commands,
                    transcript: ListState::new(0, ListAlignment::Bottom, px(500.)),
                    input: Input::new(),
                    armed: None,
                    stop_send: None,
                    live_due: false,
                    seen: None,
                    focus: focus.clone(),
                    drawer: None,
                    drawer_sends: vec![],
                    undo: UndoStack::new(),
                    coding: Coding::default(),
                    worktrees_asked: HashMap::new(),
                    theme,
                    t,
                    lifecycle: Lifecycle::default(),
                    server_label,
                    overlay: Overlay::None,
                    sidebar: None,
                    width: 1280.,
                    expanded: Expanded::default(),
                    hovered: None,
                    toast: None,
                    toast_undo: false,
                    stash: PromptStash::new(),
                    show_settled: false,
                    find: None,
                    find_focused: false,
                    drawer_focused: false,
                    composing: false,
                    starting: None,
                    first_prompt: false,
                    transcript_sig: (0, 0, String::new()),
                    dismissed_request: None,
                    asked_cwd: None,
                }
            });
            window.focus(&focus);
            view
        })
        .expect("a window");
        cx.activate(true);
    });
}

fn is_dark(appearance: WindowAppearance) -> bool {
    matches!(
        appearance,
        WindowAppearance::Dark | WindowAppearance::VibrantDark
    )
}

/// The shortcuts of the menus; Esc, Enter, and the keys of the fields go
/// through the key handler of the window.
fn key_bindings() -> Vec<KeyBinding> {
    vec![
        KeyBinding::new("cmd-q", Quit, None),
        KeyBinding::new("cmd-h", Hide, None),
        KeyBinding::new("cmd-,", OpenSettings, None),
        KeyBinding::new("cmd-n", NewThread, None),
        KeyBinding::new("cmd-shift-n", NewWorktreeThread, None),
        KeyBinding::new("cmd-o", OpenFolder, None),
        KeyBinding::new("cmd-z", Undo, None),
        KeyBinding::new("cmd-c", CopyText, None),
        KeyBinding::new("cmd-v", PasteText, None),
        KeyBinding::new("cmd-f", Find, None),
        KeyBinding::new("cmd-b", ToggleSidebar, None),
        KeyBinding::new("cmd-d", ToggleDrawer, None),
        KeyBinding::new("cmd-k", OpenPalette, None),
        KeyBinding::new("cmd-.", Interrupt, None),
        KeyBinding::new("cmd-e", SettleThread, None),
        KeyBinding::new("cmd-s", StashPrompt, None),
    ]
}

/// The native menu bar of macOS.
fn menus() -> Vec<Menu> {
    vec![
        Menu {
            name: "Helyx Code".into(),
            items: vec![
                MenuItem::action("About Helyx Code", About),
                MenuItem::separator(),
                MenuItem::action("Settings…", OpenSettings),
                MenuItem::separator(),
                MenuItem::os_submenu("Services", SystemMenuType::Services),
                MenuItem::separator(),
                MenuItem::action("Hide Helyx Code", Hide),
                MenuItem::action("Quit Helyx Code", Quit),
            ],
        },
        Menu {
            name: "File".into(),
            items: vec![
                MenuItem::action("New Thread", NewThread),
                MenuItem::action("New Worktree Thread", NewWorktreeThread),
                MenuItem::separator(),
                MenuItem::action("Open Project Folder…", OpenFolder),
            ],
        },
        Menu {
            name: "Edit".into(),
            items: vec![
                MenuItem::action("Undo Sidebar Action", Undo),
                MenuItem::separator(),
                MenuItem::os_action("Copy", CopyText, OsAction::Copy),
                MenuItem::os_action("Paste", PasteText, OsAction::Paste),
                MenuItem::separator(),
                MenuItem::action("Stash or Restore Draft", StashPrompt),
                MenuItem::separator(),
                MenuItem::action("Find", Find),
            ],
        },
        Menu {
            name: "View".into(),
            items: vec![
                MenuItem::action("Toggle Sidebar", ToggleSidebar),
                MenuItem::action("Diff & Git Drawer", ToggleDrawer),
                MenuItem::action("Command Palette", OpenPalette),
                MenuItem::separator(),
                MenuItem::action("Cycle Theme", CycleTheme),
            ],
        },
        Menu {
            name: "Session".into(),
            items: vec![
                MenuItem::action("Interrupt Turn", Interrupt),
                MenuItem::action("Compact Context", CompactSession),
                MenuItem::action("Settle Thread", SettleThread),
            ],
        },
    ]
}

/// The state of the shared thread that one frame draws, as one snapshot.
struct Snapshot {
    feed: bool,
    records: Vec<Record>,
    more: bool,
    worktrees: Vec<Worktree>,
    live: Vec<LiveSession>,
    followed: Option<String>,
    line: String,
    running: bool,
    saved: Vec<SavedSession>,
    saved_next: Option<String>,
    requests: Vec<RequestLine>,
    providers: Vec<Provider>,
}

impl Snapshot {
    /// The folder of the followed session.
    fn followed_cwd(&self) -> Option<&str> {
        let followed = self.followed.as_deref()?;
        (self.records.iter())
            .find(|record| record.session == followed)
            .map(|record| record.cwd.as_str())
            .or_else(|| {
                (self.live.iter())
                    .find(|session| session.id == followed)
                    .map(|session| session.cwd.as_str())
            })
    }

    /// The title of the followed session.
    fn followed_title(&self) -> Option<String> {
        let followed = self.followed.as_deref()?;
        (self.records.iter())
            .find(|record| record.session == followed)
            .map(|record| texts(record, &self.records).title)
            .or_else(|| {
                (self.saved.iter())
                    .find(|session| session.id == followed)
                    .map(|session| session.prompt.clone())
            })
    }
}

impl Desktop {
    /// One beat of the redraw timer: the changes of the network thread, and
    /// the end of the toast.
    fn tick(&mut self, changed: bool, cx: &mut Context<Self>) {
        if changed {
            self.changed(cx);
        } else if !self.lifecycle.ever_ready() {
            // The full-window state of the server shows the end of a retry.
            cx.notify();
        } else if self
            .toast
            .as_ref()
            .is_some_and(|(_, at)| at.elapsed() > UNDO_WINDOW)
        {
            self.toast = None;
            cx.notify();
        }
    }

    /// The network thread changed the state.
    fn changed(&mut self, cx: &mut Context<Self>) {
        self.settle();
        self.default_cwd();
        self.ask_worktrees();
        self.refresh_live();
        self.sync_coding();
        cx.notify();
    }

    /// The models of the providers, the followed session and its model for
    /// the composer controls, and the worktrees that the card badges of the
    /// feed need. A new thread of this window takes the default permission
    /// mode, and its first prompt.
    fn sync_coding(&mut self) {
        let due = {
            // The guard borrows the field, so the other fields change under it.
            let shared = self
                .shared
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            self.coding.models = models_of(&shared.providers);
            let followed = shared.followed.as_deref();
            let model = followed
                .and_then(|session| shared.client.state(session))
                .map(|state| state.model.as_str())
                .filter(|model| !model.is_empty());
            self.coding.follow(followed, model);
            triage::worktrees_due(shared.client.records().rows(), &mut self.worktrees_asked)
        };
        for cwd in due {
            self.send_command(Command::Worktrees(cwd));
        }
        let followed = self.coding.session.clone();
        if let Some(before) = &self.starting
            && followed.is_some()
            && followed != *before
        {
            self.starting = None;
            self.composing = false;
            self.expanded.clear();
            if let Some(operation) = self.coding.set_permission(chrome::DEFAULT_PERMISSION) {
                self.send(operation);
            }
            if std::mem::take(&mut self.first_prompt) {
                self.send_composer();
            }
        }
    }

    /// A triage action on the row of `session`, from a click: it is sent, a
    /// toast offers its undo, and Cmd+Z within `undo::UNDO_WINDOW` sends its
    /// inverse.
    fn organize(&mut self, session: &str, action: Organize) {
        let record = (self.shared().client.records().rows().iter())
            .find(|record| record.session == session)
            .cloned();
        if let Some(record) = record {
            let operation = triage::organize(&mut self.undo, &record, action, Instant::now());
            self.send(operation);
            self.toast = Some((chrome::triage_toast(action), Instant::now()));
            self.toast_undo = true;
        }
    }

    /// A click on the composer control `id`: its next choice.
    fn choose(&mut self, id: &str) {
        if let Some(operation) = self.coding.choose(id) {
            self.send(operation);
        }
    }

    /// Asks the live sessions again after the server answered a `stop` with
    /// `ok` on a server with no Hub: the stopped session already left the
    /// live list, and no push carries the new one. With a records feed the
    /// feed sends the change, and no path sets `live_due`.
    fn refresh_live(&mut self) {
        if !self.live_due {
            return;
        }
        self.live_due = false;
        self.send_command(Command::Live);
    }

    /// The state of the network thread. A panic of the thread while it held
    /// the lock leaves its last state, which the window shows on.
    fn shared(&self) -> std::sync::MutexGuard<'_, Shared> {
        self.shared
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The session that the window follows and whether its turn runs.
    fn followed(&self) -> (Option<String>, bool) {
        let shared = self.shared();
        let followed = shared.followed.clone();
        let running = followed
            .as_deref()
            .and_then(|session| shared.client.state(session))
            .is_some_and(|state| state.running);
        (followed, running)
    }

    /// The state of the input that the network thread changed: the outcomes
    /// of the sends that the window waits for, and the asks of the followed
    /// session.
    fn settle(&mut self) {
        // The guard borrows the field of the shared state, and the input is
        // another field, so the states go in without a copy.
        let mut shared = self
            .shared
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let outcomes = std::mem::take(&mut shared.outcomes);
        let git = std::mem::take(&mut shared.git);
        let session = shared.followed.clone();
        let asks: &[Ask] = shared
            .followed
            .as_deref()
            .and_then(|session| shared.client.state(session))
            .map_or(&[], |state| &state.asks);
        // A stop whose reply asks for a fresh live list; a pending report
        // waits, and a failed one stops the wait. A records feed sends the
        // change itself, so only a server with no Hub asks again.
        if let Some(send) = self.stop_send
            // One read can hold the pending report and the reply: the last counts.
            && let Some((_, outcome)) = outcomes.iter().rev().find(|(id, _)| *id == send)
        {
            match outcome {
                SendOutcome::Pending => {}
                SendOutcome::Ok => {
                    self.stop_send = None;
                    if !shared.records {
                        self.live_due = true;
                    }
                }
                SendOutcome::Failed(_) => self.stop_send = None,
            }
        }
        self.input.settle_outcomes(&outcomes);
        self.input.sync(asks, session.as_deref());
        drop(shared);
        self.drawer_settle(&outcomes, &git);
    }

    /// The git replies and the outcomes of the sends of the drawer.
    fn drawer_settle(&mut self, outcomes: &[(SendId, SendOutcome)], git: &[Reply]) {
        for (send, outcome) in outcomes {
            if !self.drawer_sends.contains(send) || *outcome == SendOutcome::Pending {
                continue;
            }
            self.drawer_sends.retain(|id| id != send);
            if let (SendOutcome::Failed(text), Some(drawer)) = (outcome, self.drawer.as_mut()) {
                drawer.failed(text);
            }
        }
        for reply in git {
            if let Some(drawer) = self.drawer.as_mut() {
                let intent = drawer.apply(reply);
                self.drawer_intent(intent);
            }
        }
    }

    /// Opens the drawer on the folder of the followed session, else of the
    /// folder field, and asks its diff; or closes it.
    fn toggle_drawer(&mut self) {
        if self.drawer.take().is_some() {
            self.drawer_focused = false;
            return;
        }
        let cwd = {
            let shared = self.shared();
            let followed = shared.followed.as_deref();
            (shared.live.iter())
                .find(|session| Some(session.id.as_str()) == followed)
                .map(|session| session.cwd.clone())
                .or_else(|| {
                    (shared.client.records().rows().iter())
                        .find(|record| Some(record.session.as_str()) == followed)
                        .map(|record| record.cwd.clone())
                })
        };
        let cwd = cwd.unwrap_or_else(|| self.input.cwd.text().to_owned());
        self.open_drawer(&cwd);
    }

    /// Opens the drawer on `cwd` and asks its diff.
    fn open_drawer(&mut self, cwd: &str) {
        let mut drawer = DiffDrawer::new(cwd);
        let intent = drawer.refresh();
        self.drawer = Some(drawer);
        self.drawer_focused = true;
        self.drawer_intent(intent);
    }

    fn drawer_scope(&mut self, scope: DiffScope, cx: &mut Context<Self>) {
        if let Some(drawer) = self.drawer.as_mut() {
            let intent = drawer.set_scope(scope);
            self.drawer_intent(intent);
        }
        cx.notify();
    }

    /// Acts on what the drawer asks: a numbered send, whose failure the
    /// drawer shows, or text for the composer.
    fn drawer_intent(&mut self, intent: diff_drawer::Intent) {
        match intent {
            diff_drawer::Intent::None => {}
            diff_drawer::Intent::Send(operation) => {
                let send = self.input.send_number();
                self.drawer_sends.push(send);
                let command = Command::Operation {
                    send: Some(send),
                    operation,
                };
                if self.commands.send(command).is_err()
                    && let Some(drawer) = self.drawer.as_mut()
                {
                    drawer.failed("not sent: the network thread stopped");
                }
            }
            diff_drawer::Intent::Attach(text) => {
                self.input.focus = Focus::Composer;
                self.input.paste(&text);
            }
        }
    }

    /// The folder of a new session, until the user gives one: the newest
    /// saved session, else the first live one, else the first record of the
    /// feed.
    fn default_cwd(&mut self) {
        let cwd = {
            let shared = self.shared();
            (shared.saved.first())
                .map(|session| session.cwd.clone())
                .or_else(|| shared.live.first().map(|session| session.cwd.clone()))
                .or_else(|| {
                    (shared.client.records().rows().first()).map(|record| record.cwd.clone())
                })
        };
        if let Some(cwd) = cwd {
            self.input.default_cwd(&cwd);
        }
    }

    /// The id of the worktree toggle of a new session, from the slot.
    fn worktree_toggle(&self) -> Option<&'static str> {
        (self.coding.new_session().into_iter()).find_map(|option| match option {
            SessionOption::Toggle { id, .. } => Some(id),
            SessionOption::Text { .. } => None,
        })
    }

    /// The Welcome view of a new thread; with `worktree`, in a new worktree
    /// when the folder is a Git repository.
    fn new_thread(&mut self, worktree: bool) {
        self.overlay.close();
        self.composing = true;
        self.starting = None;
        self.input.focus = Focus::Composer;
        if let Some(id) = self.worktree_toggle() {
            let allowed = {
                let shared = self.shared();
                chrome::worktree_guard(self.input.cwd.text(), &shared.worktrees).is_ok()
            };
            if (worktree && allowed) != self.input.options.on(id) {
                self.input.options.toggle(id);
            }
        }
    }

    /// The native folder picker; the folder goes in the folder field.
    fn open_folder(&mut self, cx: &mut Context<Self>) {
        self.overlay.close();
        let paths = cx.prompt_for_paths(PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: Some("Open".into()),
        });
        cx.spawn(async move |this, cx| {
            if let Ok(Ok(Some(paths))) = paths.await
                && let Some(path) = paths.into_iter().next()
            {
                let _ = this.update(cx, |view: &mut Desktop, cx| {
                    view.choose_folder(&path.to_string_lossy());
                    cx.notify();
                });
            }
        })
        .detach();
    }

    /// The folder of the next thread: the Welcome view shows it, and its
    /// worktrees are asked, so the worktree toggle knows a Git repository.
    fn choose_folder(&mut self, cwd: &str) {
        self.input.cwd.set(cwd);
        self.composing = true;
        self.input.focus = Focus::Composer;
        if let Some(id) = self.worktree_toggle()
            && self.input.options.on(id)
        {
            self.input.options.toggle(id);
        }
        self.ask_worktrees();
    }

    /// Asks the worktrees of the folder field once it changed, so the
    /// worktree toggle of the Welcome view knows a Git repository.
    fn ask_worktrees(&mut self) {
        let cwd = self.input.cwd.text();
        if cwd.is_empty() || self.asked_cwd.as_deref() == Some(cwd) {
            return;
        }
        let cwd = cwd.to_owned();
        self.asked_cwd = Some(cwd.clone());
        self.send_command(Command::Worktrees(cwd));
    }

    /// Starts a thread in the folder of the Welcome view; the composer text
    /// goes as its first prompt once the thread is followed.
    fn start_thread(&mut self) {
        if self.input.cwd.is_empty() {
            self.input.notice = Some("Choose a project folder to start a thread".into());
            return;
        }
        if let Some(start) = self.input.start() {
            self.starting = Some(self.followed().0);
            self.first_prompt = !self.input.composer.text.is_empty();
            self.send(start);
        }
    }

    /// Enter in the composer, from the Send button or a new thread.
    fn send_composer(&mut self) {
        let (session, running) = self.followed();
        let enter = Press {
            key: "enter",
            shift: false,
            alt: false,
            platform: false,
            control: false,
            text: None,
        };
        self.input.focus = Focus::Composer;
        if let Intent::Send { send, operation } =
            self.input.press(enter, session.as_deref(), running)
        {
            self.send_operation(send, operation);
        }
    }

    /// The Send button: a new thread in the Welcome view, else the composer.
    fn submit(&mut self) {
        let session = self.followed().0;
        if self.composing || session.is_none() {
            self.start_thread();
        } else {
            self.send_composer();
        }
    }

    /// Cmd+S: the composer text goes to the stash of the thread, or an
    /// empty composer takes its last draft back. The Welcome view of a new
    /// thread has a stash of its own. A text whose send waits stays.
    fn toggle_stash(&mut self) {
        if !self.input.composer_editable() {
            return;
        }
        let session = self.followed().0.filter(|_| !self.composing);
        let key = session.as_deref().unwrap_or_default();
        let toast = match self.stash.toggle(key, &mut self.input.composer.text) {
            Toggle::Stashed => stash::STASHED_TOAST,
            Toggle::Restored => stash::RESTORED_TOAST,
            Toggle::Nothing => return,
        };
        self.input.focus = Focus::Composer;
        self.toast = Some((toast.into(), Instant::now()));
        self.toast_undo = false;
    }

    /// Interrupts the running turn of the followed session.
    fn interrupt(&mut self) {
        let (session, running) = self.followed();
        if let (Some(session), true) = (session, running) {
            self.send(Operation::abort(&session));
        }
    }

    /// Follows the session of a row or a palette entry; a stopped one is
    /// resumed, and its reply follows it.
    fn open_thread(&mut self, session: &str, stopped: bool) {
        self.composing = false;
        self.starting = None;
        self.expanded.clear();
        self.find = None;
        self.find_focused = false;
        match stopped {
            true => self.send(Operation::resume(session)),
            false => self.send_command(Command::Follow(session.to_owned())),
        }
    }

    /// An app command of the menus or the palette.
    fn command(&mut self, command: AppCommand, cx: &mut Context<Self>) {
        self.overlay.close();
        match command {
            AppCommand::NewThread => self.new_thread(false),
            AppCommand::NewWorktreeThread => self.new_thread(true),
            AppCommand::OpenFolder => self.open_folder(cx),
            AppCommand::ToggleDrawer => self.toggle_drawer(),
            AppCommand::ToggleSidebar => {
                self.sidebar = chrome::toggle_sidebar(self.width, self.sidebar);
            }
            AppCommand::Settings => self.overlay.open_settings(None),
            AppCommand::CycleTheme => self.theme = self.theme.next(),
            AppCommand::Compact => {
                let session = self.followed().0;
                self.compact(session.as_deref());
            }
        }
        cx.notify();
    }

    /// The entry of the palette that Enter or a click runs.
    fn run_entry(&mut self, entry: PaletteEntry, cx: &mut Context<Self>) {
        match entry {
            PaletteEntry::Command(command) => self.command(command, cx),
            PaletteEntry::Thread { session, .. } => {
                self.overlay.close();
                let stopped = {
                    let shared = self.shared();
                    let record = (shared.client.records().rows().iter())
                        .find(|record| record.session == session)
                        .map(|record| record.status == Status::Stopped);
                    record.unwrap_or(true)
                };
                self.open_thread(&session, stopped);
                cx.notify();
            }
        }
    }

    /// The threads that the palette lists: the feed, then the saved sessions
    /// that it does not hold.
    fn palette_threads(&self) -> Vec<(String, String)> {
        let shared = self.shared();
        let rows = shared.client.records().rows();
        let feed = (rows.iter()).map(|record| (record.session.clone(), texts(record, rows).title));
        let saved = (shared.saved.iter())
            .filter(|session| !rows.iter().any(|row| row.session == session.id))
            .map(|session| (session.id.clone(), session.prompt.clone()));
        feed.chain(saved).collect()
    }

    /// Cmd+Z: the focused field while it holds text, else the last triage.
    fn undo(&mut self) -> bool {
        let field_has_text = match self.input.focus {
            Focus::Composer => !self.input.composer.text.is_empty(),
            Focus::Cwd => !self.input.cwd.is_empty(),
            Focus::Model => !self.input.model.is_empty(),
            Focus::Option(id) => !self.input.options.get(id).is_empty(),
        };
        match chrome::undo_target(field_has_text || self.find_focused) {
            UndoTarget::Text => false,
            UndoTarget::Triage => match self.undo.undo(Instant::now()) {
                Some(operation) => {
                    self.send(operation);
                    self.toast = None;
                    true
                }
                None => false,
            },
        }
    }

    /// Cmd+F: the diff filter of a focused drawer, else the transcript find.
    fn find(&mut self) {
        match chrome::find_target(self.drawer.is_some(), self.drawer_focused) {
            FindTarget::DiffFilter => {
                if let Some(drawer) = self.drawer.as_mut() {
                    drawer.set_focus(Some(Field::Search));
                }
            }
            FindTarget::Transcript => {
                self.find
                    .get_or_insert_with(|| Text::bounded(MAX_FIND_BYTES));
                self.find_focused = true;
            }
        }
    }

    /// Esc, in the order of `chrome::esc`. False when the input takes it.
    fn escape(&mut self, press: Press<'_>) -> bool {
        let (session, running) = self.followed();
        let context = EscContext {
            overlay: self.overlay.is_open(),
            drawer_field: (self.drawer.as_ref()).is_some_and(|drawer| drawer.focus().is_some()),
            find: self.find.is_some(),
            field: self.input.focus != Focus::Composer,
            running,
        };
        match chrome::esc(context) {
            Esc::CloseOverlay => self.overlay.close(),
            Esc::CloseDrawerField => {
                if let Some(drawer) = self.drawer.as_mut() {
                    drawer.press(press);
                }
            }
            Esc::CloseFind => {
                self.find = None;
                self.find_focused = false;
            }
            Esc::BlurField => self.input.focus = Focus::Composer,
            Esc::Interrupt => self.interrupt(),
            Esc::Pass => {
                // An approval takes Esc as Deny; a new thread goes back to
                // the followed one.
                if let Some(panel) = &self.input.ask
                    && let Kind::Approval(_) = panel.kind
                {
                    let answer = panel.approval(false);
                    self.answer_with(session.as_deref(), answer);
                    return true;
                }
                if self.composing && session.is_some() {
                    self.composing = false;
                    return true;
                }
                return false;
            }
        }
        true
    }

    /// A key while the palette is open: its query and its selection.
    fn palette_key(&mut self, press: Press<'_>, cx: &mut Context<Self>) {
        let Overlay::Palette { query, selected } = &self.overlay else {
            return;
        };
        let entries = chrome::palette_entries(query, &self.palette_threads());
        let selected = *selected;
        match press.key {
            "up" => self.overlay.move_selection(-1, entries.len()),
            "down" => self.overlay.move_selection(1, entries.len()),
            "enter" => {
                if let Some(entry) = entries.into_iter().nth(selected) {
                    self.run_entry(entry, cx);
                }
            }
            "backspace" => self.overlay.backspace(),
            _ if press.platform || press.control => {}
            _ => {
                if let Some(text) = press.text.filter(|t| !t.chars().any(char::is_control)) {
                    self.overlay.type_text(text);
                }
            }
        }
    }

    /// A key of the transcript find field.
    fn find_key(&mut self, press: Press<'_>) {
        let Some(find) = self.find.as_mut() else {
            return;
        };
        match press.key {
            "backspace" => {
                find.backspace();
            }
            "left" => {
                find.left();
            }
            "right" => {
                find.right();
            }
            "enter" | "tab" => self.find_focused = false,
            _ if press.platform || press.control => {}
            _ => {
                if let Some(text) = press.text.filter(|t| !t.chars().any(char::is_control)) {
                    find.insert(text);
                }
            }
        }
    }

    /// One key of the window, in the order of the overlays, the find field,
    /// the drawer, the ask, and the input.
    fn key(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let press = Press {
            key: &event.keystroke.key,
            shift: event.keystroke.modifiers.shift,
            alt: event.keystroke.modifiers.alt,
            platform: event.keystroke.modifiers.platform,
            control: event.keystroke.modifiers.control,
            text: event.keystroke.key_char.as_deref(),
        };
        self.settle();
        // Ctrl+Z undoes the last triage too; Cmd+Z is the Undo action.
        if triage::undo_key(press) && self.undo() {
            cx.notify();
            return;
        }
        if press.key == "escape" && self.escape(press) {
            cx.notify();
            return;
        }
        if self.overlay.is_open() {
            if matches!(self.overlay, Overlay::Palette { .. }) {
                self.palette_key(press, cx);
            }
            cx.notify();
            return;
        }
        if self.find_focused {
            self.find_key(press);
            cx.notify();
            return;
        }
        if let Some(drawer) = self.drawer.as_mut()
            && let Some(intent) = drawer.press(press)
        {
            self.drawer_intent(intent);
            cx.notify();
            return;
        }
        let (session, running) = self.followed();
        let plain_enter = press.key == "enter" && !press.shift && !press.alt && !press.platform;
        // An approval takes Enter as Allow.
        if plain_enter
            && let Some(panel) = &self.input.ask
            && let Kind::Approval(_) = panel.kind
        {
            let answer = panel.approval(true);
            self.answer_with(session.as_deref(), answer);
            cx.notify();
            return;
        }
        // Enter in the composer or a field of the Welcome view starts the
        // thread.
        if plain_enter
            && self.input.ask.is_none()
            && self.input.focus != Focus::Model
            && (self.composing || session.is_none())
        {
            self.start_thread();
            cx.notify();
            return;
        }
        match self.input.press(press, session.as_deref(), running) {
            Intent::None => {}
            Intent::Send { send, operation } => self.send_operation(send, operation),
            Intent::Paste => self.paste(cx),
            Intent::Copy => self.copy(cx),
        }
        cx.notify();
    }

    fn paste(&mut self, cx: &mut Context<Self>) {
        let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) else {
            return;
        };
        let line = text.lines().next().unwrap_or_default();
        if matches!(self.overlay, Overlay::Palette { .. }) {
            self.overlay.type_text(line);
        } else if self.find_focused
            && let Some(find) = self.find.as_mut()
        {
            find.insert(line);
        } else if self.input.pastes_into_composer() {
            // A large paste goes to a file, and the composer takes its
            // reference.
            match paste::prepare_paste(clean_paste(&text), &paste::default_dir()) {
                Ok(PasteOutcome::Inline(text)) => self.input.paste(&text),
                Ok(PasteOutcome::SavedFile { reference, .. }) => self.input.paste(&reference),
                Err(error) => {
                    self.input.notice = Some(format!("The paste could not be saved: {error}"));
                }
            }
        } else {
            self.input.paste(&text);
        }
    }

    fn copy(&mut self, cx: &mut Context<Self>) {
        cx.write_to_clipboard(ClipboardItem::new_string(self.input.copy()));
    }

    /// Sends an operation of the window to the network thread. `send` is the
    /// number of a send of the composer or the answer of an ask, whose
    /// outcome settles it. A channel that the stopped thread dropped refuses
    /// the command: the input settles its number as failed, so the composer
    /// edits again and the ask shows again.
    fn send_operation(&mut self, send: Option<SendId>, operation: Operation) {
        let sent = self.commands.send(Command::Operation { send, operation });
        self.input.settle_refused(send, sent);
    }

    /// Sends an operation that no send of the composer numbers.
    fn send(&mut self, operation: Operation) {
        self.send_operation(None, operation);
    }

    /// The `compact` of the composer text: a numbered send, so `ok` empties
    /// the composer as a send does.
    fn compact(&mut self, session: Option<&str>) {
        if let Intent::Send { send, operation } = self.input.compact(session) {
            self.send_operation(send, operation);
        }
    }

    /// Hands a command with no send number to the network thread, and tells
    /// the user when the stopped thread's channel refuses it.
    fn send_command(&mut self, command: Command) {
        let sent = self.commands.send(command);
        self.input.settle_refused(None, sent);
    }

    /// The answer of the open ask, from a click: the same path as the keys.
    fn answer(&mut self, answer: Json, cx: &mut Context<Self>) {
        let session = self.followed().0;
        self.answer_with(session.as_deref(), answer);
        cx.notify();
    }

    fn answer_with(&mut self, session: Option<&str>, answer: Json) {
        if let Intent::Send { send, operation } = self.input.answer(session, answer) {
            self.send_operation(send, operation);
        }
    }

    /// The state of the shared thread for one frame, and the notification of
    /// a change while the window is not active.
    fn snapshot(&mut self, window: &Window) -> Snapshot {
        let (snapshot, seen, posted) = {
            let shared = self.shared();
            let state = shared
                .followed
                .as_deref()
                .and_then(|session| shared.client.state(session));
            // The facts of the state and the attention of its change are read
            // under the lock; the notification goes after it.
            let seen = state.map(Seen::of);
            let posted = match (self.seen.as_ref(), state) {
                (Some(before), Some(after)) if !window.is_window_active() => {
                    attention(before, after)
                }
                _ => None,
            };
            let snapshot = Snapshot {
                feed: shared.records,
                records: shared.client.records().rows().to_vec(),
                more: shared.client.records().more(),
                worktrees: shared.worktrees.clone(),
                live: shared.live.clone(),
                followed: shared.followed.clone(),
                line: shared.line.clone(),
                running: state.is_some_and(|state| state.running),
                saved: shared.saved.clone(),
                saved_next: shared.saved_next.clone(),
                requests: shared.requests.clone(),
                providers: shared.providers.clone(),
            };
            (snapshot, seen, posted)
        };
        self.seen = seen;
        if let Some(posted) = posted {
            notify::post(&posted);
        }
        snapshot
    }

    /// The last failed request that the user did not close.
    fn failed_request<'a>(&self, requests: &'a [RequestLine]) -> Option<&'a RequestLine> {
        requests.last().filter(|line| {
            matches!(line.state, RequestState::Error { .. })
                && self.dismissed_request.as_deref() != Some(line.id.as_str())
        })
    }

    /// The thread, the composer, and the drawer, beside the sidebar.
    fn workspace(
        &mut self,
        snapshot: &Snapshot,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.t;
        let layout = chrome::layout(self.width, self.sidebar);
        let welcome = self.composing || snapshot.followed.is_none();
        let main = match welcome {
            true => self.welcome_view(snapshot, cx).into_any_element(),
            false => self.thread_view(snapshot, window, cx).into_any_element(),
        };
        let notice = chrome::connection_notice(&snapshot.line);
        let drawer = (self.drawer.as_ref()).map(|drawer| self.drawer_view(drawer, cx));
        let mut center = div()
            .id("center")
            .relative()
            .flex_1()
            .min_w(px(0.))
            .h_full()
            .flex()
            .flex_col()
            .bg(rgb(t.bg_canvas))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _, _, _| this.drawer_focused = false),
            )
            .when_some(notice, |d, notice| {
                d.child(
                    div()
                        .flex()
                        .justify_center()
                        .py_1()
                        .bg(rgb(t.bg_elevated))
                        .border_b_1()
                        .border_color(rgb(t.border_subtle))
                        .text_size(px(12.))
                        .text_color(rgb(t.status_waiting))
                        .child(notice),
                )
            })
            .child(main);
        let mut beside = None;
        if let Some(drawer) = drawer {
            match layout.drawer_overlay {
                true => {
                    center = center.child(
                        div()
                            .absolute()
                            .top_0()
                            .right_0()
                            .h_full()
                            .shadow_lg()
                            .child(drawer),
                    );
                }
                false => beside = Some(drawer),
            }
        }
        div()
            .flex()
            .flex_1()
            .min_h(px(0.))
            .w_full()
            .when(layout.sidebar_visible, |d| {
                d.child(self.sidebar_view(snapshot, cx))
            })
            .child(center)
            .children(beside)
    }
}

impl Render for Desktop {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.t = self.theme.palette(is_dark(window.appearance()));
        self.width = f32::from(window.viewport_size().width);
        self.settle();
        self.default_cwd();
        let snapshot = self.snapshot(window);
        let t = self.t;
        let state = self.lifecycle.observe(&snapshot.line, Instant::now());
        let ready = state == ServerState::Ready;
        let body = match ready {
            true => self.workspace(&snapshot, window, cx).into_any_element(),
            false => self.server_view(&state, cx).into_any_element(),
        };
        let overlay = match &self.overlay {
            Overlay::None => None,
            Overlay::Palette { query, selected } => {
                Some(self.palette_view(query, *selected, cx).into_any_element())
            }
            Overlay::Settings(tab) => {
                Some(self.settings_view(*tab, &snapshot, cx).into_any_element())
            }
        };
        let toast = (self.toast.as_ref()).map(|(text, _)| self.toast_view(text, cx));
        div()
            .id("window")
            .relative()
            .flex()
            .flex_col()
            .size_full()
            .bg(rgb(t.bg_canvas))
            .text_color(rgb(t.text_primary))
            .font_family(UI_FONT)
            .text_size(px(13.))
            .track_focus(&self.focus)
            .on_key_down(
                cx.listener(|this, event: &KeyDownEvent, window, cx| this.key(event, window, cx)),
            )
            .on_action(cx.listener(|_, _: &About, window, cx| {
                let detail = format!("Version {}", env!("CARGO_PKG_VERSION"));
                // The answer is not needed: the prompt has one button.
                drop(window.prompt(PromptLevel::Info, "Helyx Code", Some(&detail), &["OK"], cx));
            }))
            .on_action(
                cx.listener(|this, _: &OpenSettings, _, cx| this.command(AppCommand::Settings, cx)),
            )
            .on_action(
                cx.listener(|this, _: &NewThread, _, cx| this.command(AppCommand::NewThread, cx)),
            )
            .on_action(cx.listener(|this, _: &NewWorktreeThread, _, cx| {
                this.command(AppCommand::NewWorktreeThread, cx)
            }))
            .on_action(
                cx.listener(|this, _: &OpenFolder, _, cx| this.command(AppCommand::OpenFolder, cx)),
            )
            .on_action(cx.listener(|this, _: &ToggleDrawer, _, cx| {
                this.command(AppCommand::ToggleDrawer, cx)
            }))
            .on_action(cx.listener(|this, _: &ToggleSidebar, _, cx| {
                this.command(AppCommand::ToggleSidebar, cx)
            }))
            .on_action(
                cx.listener(|this, _: &CycleTheme, _, cx| this.command(AppCommand::CycleTheme, cx)),
            )
            .on_action(
                cx.listener(|this, _: &CompactSession, _, cx| {
                    this.command(AppCommand::Compact, cx)
                }),
            )
            .on_action(cx.listener(|this, _: &OpenPalette, _, cx| {
                this.overlay.toggle_palette();
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &Undo, _, cx| {
                this.undo();
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &CopyText, _, cx| this.copy(cx)))
            .on_action(cx.listener(|this, _: &PasteText, _, cx| {
                this.paste(cx);
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &Find, _, cx| {
                this.find();
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &Interrupt, _, cx| {
                this.interrupt();
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &StashPrompt, _, cx| {
                this.toggle_stash();
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &SettleThread, _, cx| {
                if let Some(session) = this.followed().0 {
                    this.organize(&session, Organize::Settle);
                }
                cx.notify();
            }))
            // Any click that the stop control does not take clears its armed
            // state.
            .on_click(cx.listener(|this, _, _, cx| {
                if this.armed.take().is_some() {
                    cx.notify();
                }
            }))
            .child(self.titlebar_view(&snapshot, ready, cx))
            .child(body)
            .children(toast)
            .children(overlay)
    }
}
