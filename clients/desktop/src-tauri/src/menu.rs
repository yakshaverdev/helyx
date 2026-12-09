//! The native menu bar of Helyx Code (`docs/features/helyx-code-ux-scope.md`,
//! section 2): eight menus, as a table of entries that `build` turns into a
//! Tauri menu. A custom item emits `MENU_EVENT` with its id to the main
//! window, and the webview runs the action; a native item (copy, paste, hide,
//! quit, ...) is the item of the system and emits nothing.
//!
//! The Model and Open Recent lists change at run time, so their items open
//! the pickers of the webview. Shift+Tab and Escape stay with the webview: a
//! menu shortcut on them would take the keys from its text fields.

use tauri::menu::{
    Menu, MenuBuilder, MenuItemBuilder, PredefinedMenuItem, Submenu, SubmenuBuilder,
};
use tauri::{AppHandle, Emitter, Runtime};

/// The event that a custom menu item emits, with its id as the payload.
pub const MENU_EVENT: &str = "helyx:menu";
/// The label of the window that takes the menu events.
pub const MAIN_WINDOW: &str = "main";

/// An item of the system, which needs no handler.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Native {
    About,
    Services,
    Hide,
    HideOthers,
    ShowAll,
    Quit,
    CloseWindow,
    Undo,
    Redo,
    Cut,
    Copy,
    Paste,
    SelectAll,
    Fullscreen,
    Minimize,
    Zoom,
}

#[derive(Debug, Clone, Copy)]
enum Entry {
    /// A custom item: its id, its label, and its shortcut.
    Item(&'static str, &'static str, Option<&'static str>),
    Native(Native),
    Separator,
    Submenu(&'static str, &'static [Entry]),
}

use Entry::{Item, Separator, Submenu as Sub};

const fn item(id: &'static str, label: &'static str) -> Entry {
    Item(id, label, None)
}

const fn key(id: &'static str, label: &'static str, accelerator: &'static str) -> Entry {
    Item(id, label, Some(accelerator))
}

const fn native(native: Native) -> Entry {
    Entry::Native(native)
}

const APP: &[Entry] = &[
    native(Native::About),
    item("app.check_updates", "Check for Updates…"),
    Separator,
    key("app.settings", "Settings…", "CmdOrCtrl+,"),
    item("app.providers", "Manage Providers & Models…"),
    item("app.pair", "Pair Mobile / Remote Device…"),
    Separator,
    native(Native::Services),
    Separator,
    native(Native::Hide),
    native(Native::HideOthers),
    native(Native::ShowAll),
    Separator,
    native(Native::Quit),
];

const FILE: &[Entry] = &[
    key("file.new_thread", "New Thread", "CmdOrCtrl+N"),
    key(
        "file.new_worktree_thread",
        "New Worktree Thread…",
        "CmdOrCtrl+Shift+N",
    ),
    key("file.open_project", "Open Project Folder…", "CmdOrCtrl+O"),
    item("file.open_recent", "Open Recent…"),
    Separator,
    key("file.attach", "Attach File to Composer…", "Alt+CmdOrCtrl+A"),
    Sub(
        "Export Transcript",
        &[
            item("file.export_markdown", "Markdown (.md)…"),
            item("file.export_json", "JSON…"),
        ],
    ),
    Separator,
    native(Native::CloseWindow),
];

const EDIT: &[Entry] = &[
    native(Native::Undo),
    native(Native::Redo),
    Separator,
    native(Native::Cut),
    native(Native::Copy),
    native(Native::Paste),
    native(Native::SelectAll),
    Separator,
    key("edit.stash_draft", "Stash / Restore Draft", "CmdOrCtrl+S"),
    key(
        "edit.dictation",
        "Start / Stop Voice Dictation",
        "CmdOrCtrl+Shift+D",
    ),
    Separator,
    key("edit.find", "Find in Thread…", "CmdOrCtrl+F"),
    key("edit.search_threads", "Search All Threads…", "CmdOrCtrl+K"),
];

const VIEW: &[Entry] = &[
    key("view.toggle_sidebar", "Toggle Sidebar", "CmdOrCtrl+B"),
    Sub(
        "Sidebar Grouping",
        &[
            item("view.group_inbox", "By Inbox Status"),
            item("view.group_project", "By Project"),
        ],
    ),
    item("view.show_settled", "Show Settled Threads"),
    Separator,
    key("view.diff_drawer", "Diff & Git Drawer", "CmdOrCtrl+D"),
    key("view.files_drawer", "Files Drawer", "CmdOrCtrl+E"),
    key(
        "view.checkpoints_drawer",
        "Checkpoints Drawer",
        "CmdOrCtrl+Shift+H",
    ),
    key("view.terminal", "Embedded Terminal", "CmdOrCtrl+J"),
    Separator,
    Sub(
        "Appearance",
        &[
            item("view.appearance_system", "System"),
            item("view.appearance_dark", "Dark"),
            item("view.appearance_light", "Light"),
        ],
    ),
    key("view.zoom_in", "Zoom In", "CmdOrCtrl+="),
    key("view.zoom_out", "Zoom Out", "CmdOrCtrl+-"),
    key("view.zoom_reset", "Actual Size", "CmdOrCtrl+0"),
    Separator,
    native(Native::Fullscreen),
];

const THREAD: &[Entry] = &[
    key("thread.interrupt", "Interrupt / Stop Turn", "CmdOrCtrl+."),
    key("thread.aside", "Side Chat (/btw)…", "CmdOrCtrl+/"),
    key(
        "thread.handoff",
        "Handoff to Fresh Thread…",
        "CmdOrCtrl+Shift+O",
    ),
    item("thread.compact", "Compact Conversation"),
    Separator,
    item("thread.model", "Model…"),
    Sub(
        "Permission Mode",
        &[
            item(
                "thread.permission_supervised",
                "Supervised (Ask before every tool)",
            ),
            item(
                "thread.permission_auto_accept_edits",
                "Auto-accept Edits (Default)",
            ),
            item("thread.permission_auto", "Auto"),
            item("thread.permission_full_access", "Full Access"),
        ],
    ),
    Sub(
        "Interaction Mode",
        &[
            item("thread.mode_build", "Build"),
            item("thread.mode_plan", "Plan"),
        ],
    ),
    Separator,
    key("thread.pin", "Pin / Unpin Thread", "CmdOrCtrl+P"),
    Sub(
        "Snooze",
        &[
            item("thread.snooze_hour", "1 Hour"),
            item("thread.snooze_tomorrow", "Tomorrow Morning"),
            item("thread.snooze_week", "Next Week"),
        ],
    ),
    key("thread.settle", "Settle Thread", "CmdOrCtrl+Shift+E"),
    item("thread.archive", "Archive Thread"),
    item("thread.mark_read", "Mark as Read"),
];

const GIT: &[Entry] = &[
    key("git.refresh", "Refresh Diff", "CmdOrCtrl+R"),
    Sub(
        "Diff Scope",
        &[
            item("git.scope_uncommitted", "Uncommitted Changes"),
            item("git.scope_branch", "Branch vs Base"),
            item("git.scope_last_turn", "Last Turn"),
        ],
    ),
    Separator,
    key("git.commit", "Commit Changes…", "CmdOrCtrl+Shift+C"),
    key("git.push", "Push Branch…", "CmdOrCtrl+Shift+P"),
    item("git.pull_request", "Create Pull Request…"),
    Separator,
    Sub(
        "Worktrees",
        &[
            item("git.worktree_new", "New Worktree for Current Project…"),
            item("git.worktrees", "List / Clean Up Worktrees…"),
        ],
    ),
    Sub(
        "Checkpoints",
        &[
            // The drawer item of the View menu holds Shift+Cmd+H.
            item("git.checkpoints", "View Turn Checkpoints"),
            item("git.checkpoint_restore_last", "Restore Last Checkpoint…"),
        ],
    ),
];

// macOS adds Bring All to Front and the list of windows to the menu that
// `build` marks as the Window menu.
const WINDOW: &[Entry] = &[native(Native::Minimize), native(Native::Zoom)];

const HELP: &[Entry] = &[
    key("help.shortcuts", "Keyboard Shortcuts", "CmdOrCtrl+Shift+/"),
    item("help.docs", "Helyx Documentation"),
    item("help.server_logs", "View Server Logs"),
    item("help.diagnostics", "Copy Diagnostics Info"),
];

/// The menus of the bar, in order.
const MENUS: &[(&str, &[Entry])] = &[
    ("Helyx Code", APP),
    ("File", FILE),
    ("Edit", EDIT),
    ("View", VIEW),
    ("Thread", THREAD),
    ("Git", GIT),
    ("Window", WINDOW),
    ("Help", HELP),
];

/// The menu bar of the app.
pub fn build<R: Runtime>(app: &AppHandle<R>) -> tauri::Result<Menu<R>> {
    let mut bar = MenuBuilder::new(app);
    for (title, entries) in MENUS {
        let submenu = submenu(app, title, entries)?;
        #[cfg(target_os = "macos")]
        match *title {
            "Window" => submenu.set_as_windows_menu_for_nsapp()?,
            "Help" => submenu.set_as_help_menu_for_nsapp()?,
            _ => {}
        }
        bar = bar.item(&submenu);
    }
    bar.build()
}

/// Emits the id of a custom item to the main window.
pub fn emit<R: Runtime>(app: &AppHandle<R>, id: &str) {
    if let Err(error) = app.emit_to(MAIN_WINDOW, MENU_EVENT, id) {
        eprintln!("helyx-code: could not emit the menu item {id}: {error}");
    }
}

fn submenu<R: Runtime>(
    app: &AppHandle<R>,
    title: &str,
    entries: &[Entry],
) -> tauri::Result<Submenu<R>> {
    let mut menu = SubmenuBuilder::new(app, title);
    for entry in entries {
        menu = match *entry {
            Item(id, label, accelerator) => {
                let mut item = MenuItemBuilder::with_id(id, label);
                if let Some(accelerator) = accelerator {
                    item = item.accelerator(accelerator);
                }
                menu.item(&item.build(app)?)
            }
            Entry::Native(native) => menu.item(&predefined(app, native)?),
            Separator => menu.separator(),
            Sub(title, entries) => menu.item(&submenu(app, title, entries)?),
        };
    }
    menu.build()
}

fn predefined<R: Runtime>(
    app: &AppHandle<R>,
    native: Native,
) -> tauri::Result<PredefinedMenuItem<R>> {
    match native {
        Native::About => PredefinedMenuItem::about(app, Some("About Helyx Code"), None),
        Native::Services => PredefinedMenuItem::services(app, None),
        Native::Hide => PredefinedMenuItem::hide(app, Some("Hide Helyx Code")),
        Native::HideOthers => PredefinedMenuItem::hide_others(app, None),
        Native::ShowAll => PredefinedMenuItem::show_all(app, None),
        Native::Quit => PredefinedMenuItem::quit(app, Some("Quit Helyx Code")),
        Native::CloseWindow => PredefinedMenuItem::close_window(app, None),
        Native::Undo => PredefinedMenuItem::undo(app, None),
        Native::Redo => PredefinedMenuItem::redo(app, None),
        Native::Cut => PredefinedMenuItem::cut(app, None),
        Native::Copy => PredefinedMenuItem::copy(app, None),
        Native::Paste => PredefinedMenuItem::paste(app, None),
        Native::SelectAll => PredefinedMenuItem::select_all(app, None),
        Native::Fullscreen => PredefinedMenuItem::fullscreen(app, None),
        Native::Minimize => PredefinedMenuItem::minimize(app, None),
        Native::Zoom => PredefinedMenuItem::maximize(app, Some("Zoom")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    fn ids(entries: &[Entry], into: &mut Vec<&'static str>) {
        for entry in entries {
            match entry {
                Item(id, ..) => into.push(id),
                Sub(_, entries) => ids(entries, into),
                _ => {}
            }
        }
    }

    #[test]
    fn the_bar_has_the_eight_menus_of_the_scope() {
        let titles: Vec<&str> = MENUS.iter().map(|(title, _)| *title).collect();
        assert_eq!(
            titles,
            [
                "Helyx Code",
                "File",
                "Edit",
                "View",
                "Thread",
                "Git",
                "Window",
                "Help"
            ]
        );
    }

    #[test]
    fn each_custom_item_has_its_own_id_in_its_menu() {
        let mut all = vec![];
        for (_, entries) in MENUS {
            ids(entries, &mut all);
        }
        let unique: HashSet<_> = all.iter().collect();
        assert_eq!(unique.len(), all.len(), "a menu id is used twice");
        assert!(all.iter().all(|id| id.contains('.')));
    }

    #[test]
    fn each_shortcut_is_used_once() {
        fn keys(entries: &[Entry], into: &mut Vec<&'static str>) {
            for entry in entries {
                match entry {
                    Item(_, _, Some(key)) => into.push(key),
                    Sub(_, entries) => keys(entries, into),
                    _ => {}
                }
            }
        }
        let mut all = vec![];
        for (_, entries) in MENUS {
            keys(entries, &mut all);
        }
        let unique: HashSet<_> = all.iter().collect();
        assert_eq!(unique.len(), all.len(), "a shortcut is used twice");
    }
}
