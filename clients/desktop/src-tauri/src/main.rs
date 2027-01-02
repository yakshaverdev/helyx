//! Helyx Desktop, the Tauri v2 desktop shell over the thin Rust transport tunnel.
//! Rust owns TLS/SPKI pinning, Ed25519/token handshake,
//! local server discovery, paired server storage, native menus, and OS file
//! helpers; `clients/shared/wire/` owns wire protocol state and operations.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod menu;
mod network;
mod state;

use helyx_client_net::Server;
use network::{Network, WireTunnelEvent};
use state::{Connect, HostInfo, PairedServerView, SavedPaste, ServerTarget, Servers};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tauri::ipc::Channel;
use tauri::{AppHandle, Emitter, Manager, State};

/// Event emitted to the webview whenever host server metadata changes
/// (`activeServer` / `pairedServers`).
const HOST_EVENT: &str = "helyx:host";

struct Desktop {
    data_dir: PathBuf,
    client_dir: PathBuf,
    initial_cwd: Option<PathBuf>,
    safe_boot: bool,
    servers: Arc<Mutex<Servers>>,
    network: Network,
    /// Serializes server switches so two switches never interleave.
    switching: Mutex<()>,
}

impl Desktop {
    fn host_info(&self) -> HostInfo {
        let servers = self.servers.lock().unwrap();
        build_host_info(
            &self.data_dir,
            self.initial_cwd.as_deref(),
            &servers,
            self.safe_boot,
        )
    }

    fn switch<T>(
        &self,
        app: &AppHandle,
        change: impl FnOnce(&mut Servers, &Path) -> Result<(T, Option<(Connect, Option<u64>)>), String>,
    ) -> Result<T, String> {
        let _switching = self.switching.lock().unwrap();
        let (value, next, info) = {
            let mut servers = self.servers.lock().unwrap();
            let (value, next) = change(&mut servers, &self.data_dir)?;
            let info = build_host_info(
                &self.data_dir,
                self.initial_cwd.as_deref(),
                &servers,
                self.safe_boot,
            );
            (value, next, info)
        };
        let _ = app.emit_to(menu::MAIN_WINDOW, HOST_EVENT, info);
        if let Some((connect, pairing_id)) = next {
            let on_paired = make_pairing_hook(
                app.clone(),
                self.data_dir.clone(),
                self.initial_cwd.clone(),
                self.servers.clone(),
                self.safe_boot,
                pairing_id,
            );
            self.network.switch(connect, on_paired);
        }
        Ok(value)
    }
}

fn build_host_info(
    data_dir: &Path,
    initial_cwd: Option<&Path>,
    servers: &Servers,
    safe_boot: bool,
) -> HostInfo {
    HostInfo {
        data_dir: data_dir.display().to_string(),
        initial_cwd: initial_cwd.map(|cwd| cwd.display().to_string()),
        active_server: servers.active(),
        paired_servers: servers.paired().to_vec(),
        safe_boot,
    }
}

fn make_pairing_hook(
    app: AppHandle,
    data_dir: PathBuf,
    initial_cwd: Option<PathBuf>,
    servers: Arc<Mutex<Servers>>,
    safe_boot: bool,
    pairing_id: Option<u64>,
) -> Arc<dyn Fn() + Send + Sync> {
    let Some(pairing_id) = pairing_id else {
        return Arc::new(|| {});
    };
    Arc::new(move || {
        let info = {
            let mut guard = servers.lock().unwrap();
            match guard.finish_pairing(pairing_id) {
                Ok(true) => build_host_info(&data_dir, initial_cwd.as_deref(), &guard, safe_boot),
                Ok(false) => return,
                Err(err) => {
                    eprintln!("helyx-desktop: could not persist paired target: {err}");
                    return;
                }
            }
        };
        let _ = app.emit_to(menu::MAIN_WINDOW, HOST_EVENT, info);
    })
}

/// Attaches the webview's ordered `Channel<WireTunnelEvent>` (atomically
/// replaying the current epoch & status, or restarting on a fresh epoch after
/// a webview reload) and returns current `HostInfo`.
#[tauri::command]
fn tunnel_attach(desktop: State<'_, Desktop>, on_event: Channel<WireTunnelEvent>) -> HostInfo {
    let _switching = desktop.switching.lock().unwrap();
    let (connect, info) = {
        let servers = desktop.servers.lock().unwrap();
        let connect = servers.connect(&desktop.data_dir);
        let info = build_host_info(
            &desktop.data_dir,
            desktop.initial_cwd.as_deref(),
            &servers,
            desktop.safe_boot,
        );
        (connect, info)
    };
    desktop.network.attach(
        Arc::new(move |event| {
            let _ = on_event.send(event);
        }),
        connect,
        Arc::new(|| {}),
    );
    info
}

/// Sends outbound post-welcome JSON frames for `epoch`.
#[tauri::command]
fn tunnel_send(desktop: State<'_, Desktop>, epoch: u64, frames: Vec<String>) {
    desktop.network.send(epoch, frames);
}

/// Terminates `epoch` on a server protocol break and stops reconnecting.
#[tauri::command]
fn tunnel_break(desktop: State<'_, Desktop>, epoch: u64, reason: String) {
    desktop.network.break_connection(epoch, reason);
}

#[tauri::command]
fn get_host_info(desktop: State<'_, Desktop>) -> HostInfo {
    desktop.host_info()
}

#[tauri::command]
fn connect_pair(
    app: AppHandle,
    desktop: State<'_, Desktop>,
    link: String,
) -> Result<PairedServerView, String> {
    let link = state::parse_pair_link(&link)?;
    desktop.switch(&app, |servers, _| {
        let store = servers.store();
        let server = Server::pair(&link, &store)?;
        let (pairing_id, view) = servers.begin_pairing(&link);
        Ok((
            view,
            Some((Connect::Pairing { store, server }, Some(pairing_id))),
        ))
    })
}

#[tauri::command]
fn select_server(
    app: AppHandle,
    desktop: State<'_, Desktop>,
    kind: String,
    name: Option<String>,
) -> Result<(), String> {
    let target = ServerTarget::parse(&kind, name)?;
    desktop.switch(&app, |servers, data_dir| {
        let changed = servers.select(target)?;
        Ok(((), changed.then(|| (servers.connect(data_dir), None))))
    })
}

#[tauri::command]
fn remove_paired_server(
    app: AppHandle,
    desktop: State<'_, Desktop>,
    name: String,
) -> Result<(), String> {
    desktop.switch(&app, |servers, data_dir| {
        let active = servers.remove(&name)?;
        Ok(((), active.then(|| (servers.connect(data_dir), None))))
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

#[tauri::command]
fn open_external_url(url: String) -> Result<(), String> {
    if url.is_empty()
        || url.len() > 2048
        || url.bytes().any(|b| b < 0x20 || b == 0x7f)
        || url.chars().any(char::is_whitespace)
    {
        return Err("invalid URL".to_string());
    }
    let lower = url.to_ascii_lowercase();
    let valid = if let Some(rest) = lower
        .strip_prefix("https://")
        .or_else(|| lower.strip_prefix("http://"))
    {
        let host = rest.split(['/', '?', '#', ':']).next().unwrap_or("");
        !host.is_empty()
    } else if let Some(addr) = lower.strip_prefix("mailto:") {
        addr.split_once('@')
            .is_some_and(|(local, domain)| !local.is_empty() && !domain.is_empty())
    } else {
        false
    };
    if !valid {
        return Err("only http, https, and mailto URLs are allowed".to_string());
    }
    open_url_os(&url)
}

fn open_url_os(url: &str) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    let mut command = {
        let mut command = std::process::Command::new("/usr/bin/open");
        command.arg(url);
        command
    };
    #[cfg(target_os = "windows")]
    let mut command = {
        let mut command = std::process::Command::new("rundll32");
        command.args(["url.dll,FileProtocolHandler", url]);
        command
    };
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    let mut command = {
        let mut command = std::process::Command::new("xdg-open");
        command.arg(url);
        command
    };
    let mut child = command
        .spawn()
        .map_err(|error| format!("could not open URL: {error}"))?;
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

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

/// Persists a one-shot safe-boot marker in native Rust and restarts the app
/// process so even a completely hung WebKit/WebView2 renderer recovers cleanly
/// without depending on page JS or webview navigation.
fn reload_without_product(app: &AppHandle) {
    let desktop = app.state::<Desktop>();
    if let Err(error) = state::write_safe_boot_marker(&desktop.client_dir) {
        eprintln!("helyx-desktop: could not write safe-boot marker: {error}");
    }
    app.restart();
}

fn main() {
    #[cfg(target_os = "macos")]
    take_login_path();

    let arg = match state::parse_data_dir_arg(std::env::args_os()) {
        Ok(arg) => arg,
        Err(err) => {
            eprintln!("helyx-desktop: {err}");
            std::process::exit(2);
        }
    };
    let env_data_dir = std::env::var_os("HELYX_DATA_DIR").filter(|v| !v.is_empty());
    let explicit_local = arg.is_some() || env_data_dir.is_some();
    let Some(data_dir) = state::resolve_data_dir(arg, env_data_dir, std::env::var_os("HOME"))
    else {
        eprintln!("helyx-desktop: no data folder: give one, or set HELYX_DATA_DIR or HOME");
        std::process::exit(2);
    };
    let initial_cwd = state::resolve_initial_cwd();
    let client_dir = state::client_dir(std::env::var_os("HOME"), &data_dir);
    let safe_boot = state::take_safe_boot_marker(&client_dir);
    let servers = Arc::new(Mutex::new(if explicit_local {
        Servers::open_local(client_dir.clone())
    } else {
        Servers::open(client_dir.clone())
    }));
    let initial_connect = servers.lock().unwrap().connect(&data_dir);
    let network = Network::start(initial_connect, Arc::new(|| {}));

    let desktop = Desktop {
        data_dir,
        client_dir,
        initial_cwd,
        safe_boot,
        servers,
        network,
        switching: Mutex::new(()),
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(desktop)
        .menu(menu::build)
        .on_menu_event(|app, event| {
            let id = event.id().as_ref();
            if id == "app.reload_safe" {
                reload_without_product(app);
            } else {
                menu::emit(app, id);
            }
        })
        .invoke_handler(tauri::generate_handler![
            tunnel_attach,
            tunnel_send,
            tunnel_break,
            get_host_info,
            connect_pair,
            select_server,
            remove_paired_server,
            save_large_paste,
            open_in_finder,
            open_external_url,
        ])
        .run(tauri::generate_context!())
        .expect("helyx-desktop: the app could not run");
}
