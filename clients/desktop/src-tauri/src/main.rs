//! Helyx Code, the Tauri v2 desktop shell (ADR 0017). The network layer of
//! the client kit runs in-process on its own thread; a pump thread drains its
//! changes into the bridge and emits `STATE_EVENT` with the revision to the
//! webview, which reads `get_snapshot`. Each command that sends an operation
//! returns its send number, whose outcome the snapshot carries.
//!
//! `helyx-code [data folder]`: the data folder of the server is the argument,
//! else `$HELYX_DATA_DIR`, else `~/.helyx/sessions`. The app connects to the
//! local server of that folder, or to a remote server that it paired with
//! (`~/.helyx/pairings`); `~/.helyx/desktop_server.json` keeps the choice.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod menu;
mod network;
mod ops;
mod state;

use helyx_client_core::operation::Operation;
use helyx_client_net::send::SendId;
use helyx_client_net::{Command, Server, Shared};
use network::Network;
use state::{
    AppSnapshot, Bridge, Connect, PairedServerView, SavedPaste, ServerTarget, Servers,
    StartFollowUp,
};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, RecvTimeoutError, sync_channel};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager, State};

/// The event of a change of the network state, with the revision as payload.
const STATE_EVENT: &str = "helyx:state";
/// Minimum interval between consecutive `helyx:state` events while streaming (~30 Hz).
const STATE_COALESCE: Duration = Duration::from_millis(32);

/// The state that the commands share. Lock `switching` before `bridge`, and
/// `bridge` before the shared state of `network`.
struct Desktop {
    bridge: Mutex<Bridge>,
    network: Network,
    /// Held for the whole of a switch of the server, so two switches do not
    /// cross.
    switching: Mutex<()>,
}

impl Desktop {
    fn bridge(&self) -> MutexGuard<'_, Bridge> {
        self.bridge.lock().unwrap()
    }

    fn send(&self, command: Command) -> Result<(), String> {
        self.network.send(command)
    }

    /// Changes the servers with `change`. When it gives a connection, the
    /// network thread ends and a new one connects there, on a clean state.
    fn switch<T>(
        &self,
        change: impl FnOnce(&mut Servers, &Path) -> Result<(T, Option<Connect>), String>,
    ) -> Result<T, String> {
        let _switching = self.switching.lock().unwrap();
        let (value, connect) = {
            let mut bridge = self.bridge();
            let data_dir = bridge.data_dir.clone();
            change(&mut bridge.servers, &data_dir)?
        };
        if let Some(connect) = connect {
            self.network.switch(connect, || {
                let mut bridge = self.bridge();
                bridge.reset_connection(&mut self.network.shared());
            });
        }
        Ok(value)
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
        let mut shared = self.network.shared();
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
    effort: Option<String>,
    permission_mode: Option<String>,
    interaction_mode: Option<String>,
    prompt: Option<String>,
) -> Result<SendId, String> {
    let branch = ops::worktree_branch(unix_millis());
    let modes = ops::modes(permission_mode.as_deref(), interaction_mode.as_deref())?;
    let operation = ops::start(
        &cwd,
        model.as_deref(),
        worktree,
        base.as_deref(),
        &branch,
        modes,
        effort.as_deref(),
    )?;
    let prompt = prompt.filter(|prompt| !prompt.trim().is_empty());
    if let Some(prompt) = &prompt {
        // The same check as the prompt that follows the start.
        ops::message("-", prompt, "prompt")?;
    }
    let mut bridge = desktop.bridge();
    let send = bridge.send_id();
    if prompt.is_some() {
        let before = desktop.network.shared().followed.clone();
        bridge.wait_for_start(StartFollowUp {
            send,
            before,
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

/// Sends the op `op` with the JSON-encoded object `params_json`: an op that
/// the bridge has no command for, such as the op of a product extension. Gives
/// the number of the send. Its result comes once as the `custom` reply of
/// that send, and its error as the outcome of the send.
#[tauri::command]
fn invoke_op(
    desktop: State<'_, Desktop>,
    op: String,
    params_json: String,
) -> Result<SendId, String> {
    desktop.perform(ops::custom(&op, &params_json)?)
}

/// Pairs with the server of a `helyx-pair:1:` link, or of a
/// `helyx://pair?link=` URL, and connects to it. The state of the pairing is
/// saved at its welcome; a link that the server refuses shows in the line of
/// the connection.
#[tauri::command]
fn connect_pair(desktop: State<'_, Desktop>, link: String) -> Result<PairedServerView, String> {
    let link = state::parse_pair_link(&link)?;
    desktop.switch(|servers, _| {
        let store = servers.store();
        let server = Server::pair(&link, &store)?;
        let view = servers.begin_pairing(&link)?;
        Ok((view, Some(Connect::Pairing { store, server })))
    })
}

/// Connects to the local server (`local`) or to a paired one (`paired`, with
/// its name), and keeps the choice.
#[tauri::command]
fn select_server(
    desktop: State<'_, Desktop>,
    kind: String,
    name: Option<String>,
) -> Result<(), String> {
    let target = ServerTarget::parse(&kind, name)?;
    desktop.switch(|servers, data_dir| {
        let changed = servers.select(target)?;
        Ok(((), changed.then(|| servers.connect(data_dir))))
    })
}

/// Deletes a saved pairing. When its server was active, the app connects to
/// the local server.
#[tauri::command]
fn remove_paired_server(desktop: State<'_, Desktop>, name: String) -> Result<(), String> {
    desktop.switch(|servers, data_dir| {
        let active = servers.remove(&name)?;
        Ok(((), active.then(|| servers.connect(data_dir))))
    })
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

/// Drains each change of the network state into the bridge and tells the
/// webview, coalescing rapid streaming updates to at most ~30 Hz while
/// always flushing the latest revision promptly when idle, on turn end,
/// on ask changes, or on connection changes.
fn run_pump(app: AppHandle, changes: Receiver<()>) {
    std::thread::spawn(move || {
        let mut last_emit: Option<Instant> = None;
        let mut last_line = String::new();
        let mut last_asks: usize = 0;
        let mut pending: Option<u64> = None;

        loop {
            let signal = match (pending, last_emit) {
                (Some(rev), Some(at)) => {
                    let wait = STATE_COALESCE.saturating_sub(at.elapsed());
                    match changes.recv_timeout(wait) {
                        Ok(()) => Some(()),
                        Err(RecvTimeoutError::Timeout) => None,
                        Err(RecvTimeoutError::Disconnected) => {
                            let _ = app.emit_to(menu::MAIN_WINDOW, STATE_EVENT, rev);
                            break;
                        }
                    }
                }
                _ => match changes.recv() {
                    Ok(()) => Some(()),
                    Err(_) => break,
                },
            };

            if signal.is_none() {
                if let Some(revision) = pending.take() {
                    last_emit = Some(Instant::now());
                    // The webview may not be loaded yet; it reads the snapshot first.
                    let _ = app.emit_to(menu::MAIN_WINDOW, STATE_EVENT, revision);
                }
                continue;
            }

            let desktop = app.state::<Desktop>();
            let (revision, immediate) = desktop.read(|bridge, shared| {
                let revision = bridge.changed();
                let (running, asks_len) = shared
                    .followed
                    .as_deref()
                    .and_then(|id| shared.client.state(id))
                    .map_or((false, 0), |state| (state.running, state.asks.len()));
                let line_changed = shared.line != last_line;
                let asks_changed = asks_len != last_asks;
                if line_changed {
                    last_line.clone_from(&shared.line);
                }
                last_asks = asks_len;
                (revision, !running || line_changed || asks_changed)
            });

            let due = last_emit.is_none_or(|at| at.elapsed() >= STATE_COALESCE);
            if immediate || due {
                pending = None;
                last_emit = Some(Instant::now());
                // The webview may not be loaded yet; it reads the snapshot first.
                let _ = app.emit_to(menu::MAIN_WINDOW, STATE_EVENT, revision);
            } else {
                pending = Some(revision);
            }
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
    let servers = Servers::open(state::client_dir(std::env::var_os("HOME"), &data_dir));

    // One slot: a change that finds it full is in the next read anyway.
    let (changed, changes) = sync_channel::<()>(1);
    let network = Network::start(servers.connect(&data_dir), changed);

    let desktop = Desktop {
        bridge: Mutex::new(Bridge::new(data_dir, initial_cwd, servers)),
        network,
        switching: Mutex::new(()),
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(desktop)
        .menu(menu::build)
        .on_menu_event(|app, event| menu::emit(app, event.id().as_ref()))
        .setup(move |app| {
            run_pump(app.handle().clone(), changes);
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
            invoke_op,
            connect_pair,
            select_server,
            remove_paired_server,
            save_large_paste,
            open_in_finder,
        ])
        .run(tauri::generate_context!())
        .expect("helyx-code: the app could not run");
}
