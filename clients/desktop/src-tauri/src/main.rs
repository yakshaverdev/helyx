//! Helyx Code, the Tauri v2 desktop shell (ADR 0017). The network layer of
//! the client kit runs in-process on its own thread; a pump thread drains its
//! changes into the bridge and emits `STATE_EVENT` with the revision to the
//! webview, which reads `get_snapshot`. Each command that sends an operation
//! returns its send number, whose outcome the snapshot carries.
//!
//! `helyx-code [data folder]`: the data folder of the server is the argument,
//! else `$HELYX_DATA_DIR`, else `~/.helyx/sessions`.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod menu;
mod ops;
mod state;

use helyx_client_core::operation::Operation;
use helyx_client_net::send::SendId;
use helyx_client_net::{Command, Shared};
use state::{AppSnapshot, Bridge, SavedPaste, StartFollowUp};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel, sync_channel};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager, State};

/// The event of a change of the network state, with the revision as payload.
const STATE_EVENT: &str = "helyx:state";

/// The state that the commands share. Lock `bridge` before `shared`.
struct Desktop {
    bridge: Mutex<Bridge>,
    shared: Arc<Mutex<Shared>>,
    commands: Sender<Command>,
}

impl Desktop {
    fn bridge(&self) -> MutexGuard<'_, Bridge> {
        self.bridge.lock().unwrap()
    }

    fn send(&self, command: Command) -> Result<(), String> {
        (self.commands.send(command)).map_err(|_| "the network thread stopped".to_owned())
    }

    /// Sends `operation` with a new send number, and gives the number.
    fn perform(&self, operation: Operation) -> Result<SendId, String> {
        let send = self.bridge().send_id();
        self.send(Command::Operation {
            send: Some(send),
            operation,
        })?;
        Ok(send)
    }

    /// Drains the network state into the bridge, sends the follow-ups of a
    /// start, and reads the result.
    fn read<T>(&self, read: impl FnOnce(&mut Bridge, &Shared) -> T) -> T {
        let mut bridge = self.bridge();
        let mut shared = self.shared.lock().unwrap();
        let follow_ups = bridge.absorb(&mut shared);
        let value = read(&mut bridge, &shared);
        drop(shared);
        drop(bridge);
        for command in follow_ups {
            // A stopped thread shows in the connection line of the snapshot.
            let _ = self.send(command);
        }
        value
    }
}

#[tauri::command]
fn get_snapshot(desktop: State<'_, Desktop>) -> AppSnapshot {
    desktop.read(|bridge, shared| bridge.snapshot(shared))
}

#[tauri::command]
fn follow_session(desktop: State<'_, Desktop>, session_id: String) -> Result<(), String> {
    desktop.send(Command::Follow(session_id))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
fn start_session(
    desktop: State<'_, Desktop>,
    cwd: String,
    model: Option<String>,
    worktree: bool,
    base: Option<String>,
    permission_mode: Option<String>,
    interaction_mode: Option<String>,
    prompt: Option<String>,
) -> Result<SendId, String> {
    let branch = ops::worktree_branch(unix_millis());
    let operation = ops::start(&cwd, model.as_deref(), worktree, base.as_deref(), &branch)?;
    let (permission, interaction) =
        ops::modes(permission_mode.as_deref(), interaction_mode.as_deref())?;
    let prompt = prompt.filter(|prompt| !prompt.trim().is_empty());
    if let Some(prompt) = &prompt {
        // The same check as the prompt that follows the start.
        ops::message("-", prompt, "prompt")?;
    }
    let mut bridge = desktop.bridge();
    let send = bridge.send_id();
    if permission.is_some() || interaction.is_some() || prompt.is_some() {
        let before = desktop.shared.lock().unwrap().followed.clone();
        bridge.wait_for_start(StartFollowUp {
            send,
            before,
            permission,
            interaction,
            prompt,
        });
    }
    drop(bridge);
    desktop.send(Command::Operation {
        send: Some(send),
        operation,
    })?;
    Ok(send)
}

#[tauri::command]
fn resume_session(desktop: State<'_, Desktop>, session_id: String) -> Result<SendId, String> {
    desktop.perform(Operation::resume(&session_id))
}

#[tauri::command]
fn send_message(
    desktop: State<'_, Desktop>,
    session_id: String,
    text: String,
    kind: String,
) -> Result<SendId, String> {
    desktop.perform(ops::message(&session_id, &text, &kind)?)
}

#[tauri::command]
fn answer_ask(
    desktop: State<'_, Desktop>,
    session_id: String,
    ask_id: String,
    answer: serde_json::Value,
) -> Result<SendId, String> {
    desktop.perform(ops::answer(&session_id, &ask_id, &answer)?)
}

#[tauri::command]
fn abort_turn(desktop: State<'_, Desktop>, session_id: String) -> Result<SendId, String> {
    desktop.perform(Operation::abort(&session_id))
}

#[tauri::command]
fn set_model(
    desktop: State<'_, Desktop>,
    session_id: String,
    model: String,
    effort: Option<String>,
) -> Result<SendId, String> {
    desktop.perform(ops::set_model(&session_id, &model, effort.as_deref())?)
}

#[tauri::command]
fn set_mode(
    desktop: State<'_, Desktop>,
    session_id: String,
    permission_mode: Option<String>,
    interaction_mode: Option<String>,
) -> Result<SendId, String> {
    let (permission, interaction) =
        ops::modes(permission_mode.as_deref(), interaction_mode.as_deref())?;
    if permission.is_none() && interaction.is_none() {
        return Err("set_mode needs a permission mode or an interaction mode".to_owned());
    }
    desktop.perform(Operation::set_mode(&session_id, permission, interaction))
}

#[tauri::command]
fn organize_session(
    desktop: State<'_, Desktop>,
    session_id: String,
    action: String,
    snoozed_until: Option<u64>,
) -> Result<SendId, String> {
    let action = ops::organize(&action, snoozed_until)?;
    desktop.perform(Operation::session_organize(&session_id, action))
}

#[tauri::command]
fn search_sessions(
    desktop: State<'_, Desktop>,
    query: String,
    limit: Option<u32>,
) -> Result<SendId, String> {
    desktop.perform(ops::search(&query, limit)?)
}

#[tauri::command]
fn git_diff(
    desktop: State<'_, Desktop>,
    cwd: String,
    scope: String,
    base: Option<String>,
) -> Result<SendId, String> {
    desktop.perform(ops::git_diff(&cwd, &scope, base.as_deref())?)
}

#[tauri::command]
fn git_commit(
    desktop: State<'_, Desktop>,
    cwd: String,
    message: String,
    paths: Option<Vec<String>>,
) -> Result<SendId, String> {
    desktop.perform(ops::git_commit(&cwd, &message, paths)?)
}

#[tauri::command]
fn git_push(desktop: State<'_, Desktop>, cwd: String) -> Result<SendId, String> {
    desktop.perform(ops::git_push(&cwd)?)
}

#[tauri::command]
fn checkpoints_list(desktop: State<'_, Desktop>, session_id: String) -> Result<SendId, String> {
    desktop.perform(Operation::checkpoints_list(&session_id))
}

#[tauri::command]
fn checkpoints_diff(
    desktop: State<'_, Desktop>,
    session_id: String,
    from: String,
    to: Option<String>,
) -> Result<SendId, String> {
    desktop.perform(ops::checkpoints_diff(&session_id, &from, to.as_deref())?)
}

#[tauri::command]
fn checkpoints_restore(
    desktop: State<'_, Desktop>,
    session_id: String,
    turn_id: String,
) -> Result<SendId, String> {
    desktop.perform(Operation::checkpoints_restore(&session_id, &turn_id))
}

#[tauri::command]
fn pair_create(desktop: State<'_, Desktop>, name: String) -> Result<SendId, String> {
    desktop.perform(ops::pair_create(&name)?)
}

#[tauri::command]
fn pair_list(desktop: State<'_, Desktop>) -> Result<SendId, String> {
    desktop.perform(Operation::pair_list())
}

#[tauri::command]
fn pair_revoke(desktop: State<'_, Desktop>, kind: String, name: String) -> Result<SendId, String> {
    desktop.perform(ops::pair_revoke(&kind, &name)?)
}

#[tauri::command]
fn save_large_paste(text: String) -> Result<SavedPaste, String> {
    let dir = state::paste_dir(std::env::var_os("HOME"));
    state::save_large_paste(&text, &dir)
        .map_err(|error| format!("could not save the paste: {error}"))
}

#[tauri::command]
fn open_in_finder(path: String) -> Result<(), String> {
    let path = PathBuf::from(path);
    if !path.is_absolute() || !path.exists() {
        return Err(format!("{} is not a path that exists", path.display()));
    }
    reveal(&path)
}

/// Opens a folder, or shows a file in its folder, in the file manager.
fn reveal(path: &Path) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    let mut command = {
        let mut command = std::process::Command::new("/usr/bin/open");
        if !path.is_dir() {
            command.arg("-R");
        }
        command.arg(path);
        command
    };
    #[cfg(target_os = "windows")]
    let mut command = {
        let mut command = std::process::Command::new("explorer");
        command.arg(path);
        command
    };
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    let mut command = {
        let mut command = std::process::Command::new("xdg-open");
        command.arg(if path.is_dir() {
            path
        } else {
            path.parent().unwrap_or(path)
        });
        command
    };
    command
        .status()
        .map_err(|error| format!("could not open {}: {error}", path.display()))
        .map(drop)
}

fn unix_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_millis() as u64)
}

/// Runs the network layer on the server of `data_dir`, until the app ends.
fn run_network(
    data_dir: PathBuf,
    shared: Arc<Mutex<Shared>>,
    commands: Receiver<Command>,
    notify: impl Fn() + Send + 'static,
) {
    std::thread::spawn(move || {
        // The server file is read again before each connection, so a server
        // that restarted at another port and with another token is found.
        let source = move || state::read_local_server(&data_dir);
        let line = helyx_client_net::run_with(
            &source,
            None,
            &shared,
            &commands,
            &notify,
            helyx_client_net::socket::WAITS,
        );
        eprintln!("helyx-code: the network thread ended: {line}");
    });
}

/// Drains each change of the network state into the bridge and tells the
/// webview, until the network thread ends.
fn run_pump(app: AppHandle, changes: Receiver<()>) {
    std::thread::spawn(move || {
        while changes.recv().is_ok() {
            let desktop = app.state::<Desktop>();
            let revision = desktop.read(|bridge, _| bridge.changed());
            // The webview may not be loaded yet; it reads the snapshot first.
            let _ = app.emit_to(menu::MAIN_WINDOW, STATE_EVENT, revision);
        }
    });
}

/// Gives an app that Finder or the Dock launched the `PATH` of the login
/// shell of the user, as a terminal has it.
#[cfg(target_os = "macos")]
fn take_login_path() {
    let Some(shell) = std::env::var_os("SHELL") else {
        return;
    };
    if let Some(path) = state::resolve_login_path(Path::new(&shell)) {
        // SAFETY: called first in `main`, before any thread starts.
        unsafe { std::env::set_var("PATH", path) };
    }
}

fn main() {
    #[cfg(target_os = "macos")]
    take_login_path();

    // An argument that starts with `-` is a flag of the system, such as the
    // `-psn_` of an old Finder launch, not a data folder.
    let arg = std::env::args_os()
        .nth(1)
        .filter(|arg| !arg.to_string_lossy().starts_with('-'));
    let Some(data_dir) = state::resolve_data_dir(
        arg,
        std::env::var_os("HELYX_DATA_DIR"),
        std::env::var_os("HOME"),
    ) else {
        eprintln!("helyx-code: no data folder: give one, or set HELYX_DATA_DIR or HOME");
        std::process::exit(2);
    };
    let initial_cwd = state::resolve_initial_cwd();

    let shared = Arc::new(Mutex::new(Shared::new()));
    let (commands, receive) = channel();
    // One slot: a change that finds it full is in the next read anyway.
    let (changed, changes) = sync_channel::<()>(1);
    // The saved sessions of the sidebar, asked once; the thread keeps them.
    let _ = commands.send(Command::Saved { after: None });

    let desktop = Desktop {
        bridge: Mutex::new(Bridge::new(data_dir.clone(), initial_cwd)),
        shared: shared.clone(),
        commands,
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(desktop)
        .menu(menu::build)
        .on_menu_event(|app, event| menu::emit(app, event.id().as_ref()))
        .setup(move |app| {
            run_pump(app.handle().clone(), changes);
            run_network(data_dir, shared, receive, move || {
                let _ = changed.try_send(());
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            follow_session,
            start_session,
            resume_session,
            send_message,
            answer_ask,
            abort_turn,
            set_model,
            set_mode,
            organize_session,
            search_sessions,
            git_diff,
            git_commit,
            git_push,
            checkpoints_list,
            checkpoints_diff,
            checkpoints_restore,
            pair_create,
            pair_list,
            pair_revoke,
            save_large_paste,
            open_in_finder,
        ])
        .run(tauri::generate_context!())
        .expect("helyx-code: the app could not run");
}
