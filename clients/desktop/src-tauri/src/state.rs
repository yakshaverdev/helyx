//! Pure host-side helpers for the Tauri desktop shell: data/client
//! paths, local server file reading, saved paired servers, pairing link
//! parsing, and private large-paste files. Holds no Tauri type and no wire
//! domain state (which lives in `clients/shared/wire/`).

use helyx_client_core::link::{Link, name_ok};
use helyx_client_net::{FileStore, Server, Store};
use serde::{Deserialize, Serialize};
use std::ffi::OsString;
use std::fs::{DirBuilder, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// Maximum bytes of `<data_dir>/server.json`.
pub const MAX_SERVER_FILE_BYTES: u64 = 4_096;

/// Host metadata exposed to the webview on attach and on server switches.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostInfo {
    pub data_dir: String,
    pub initial_cwd: Option<String>,
    pub active_server: ActiveServerView,
    pub paired_servers: Vec<PairedServerView>,
    pub safe_boot: bool,
}

const SAFE_BOOT_MARKER: &str = "safe-boot-once";

/// Writes a one-shot marker file so the next process start boots directly into Safe Mode.
pub fn write_safe_boot_marker(client_dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(client_dir)?;
    std::fs::write(client_dir.join(SAFE_BOOT_MARKER), b"1")
}

/// Consumes the one-shot Safe Mode boot marker if present, returning `true` once.
pub fn take_safe_boot_marker(client_dir: &Path) -> bool {
    let path = client_dir.join(SAFE_BOOT_MARKER);
    std::fs::remove_file(path).is_ok()
}

// ---------------------------------------------------------------------------
// Host paths
// ---------------------------------------------------------------------------

/// Parses an optional data directory from process argv:
/// - `--data-dir <dir>` or `--data-dir=<dir>`
/// - or a first positional argument not starting with `-` (ignoring macOS
///   `-psn_*` / `-AppleLanguages "(de)"` flags).
pub fn parse_data_dir_arg<I>(args: I) -> Result<Option<OsString>, String>
where
    I: IntoIterator<Item = OsString>,
{
    let mut iter = args.into_iter().skip(1);
    let mut positional: Option<OsString> = None;
    let mut is_first = true;

    while let Some(arg) = iter.next() {
        let was_first = is_first;
        is_first = false;

        if arg == "--data-dir" {
            let Some(val) = iter.next() else {
                return Err("missing value for --data-dir".to_owned());
            };
            if val.is_empty() {
                return Err("--data-dir must not be empty".to_owned());
            }
            return Ok(Some(val));
        }
        if let Some(rest) = strip_data_dir_prefix(&arg) {
            if rest.is_empty() {
                return Err("--data-dir must not be empty".to_owned());
            }
            return Ok(Some(rest));
        }
        if was_first && !starts_with_dash(&arg) {
            positional = Some(arg);
        }
    }

    Ok(positional)
}

#[cfg(unix)]
fn strip_data_dir_prefix(arg: &OsString) -> Option<OsString> {
    use std::os::unix::ffi::{OsStrExt, OsStringExt};
    arg.as_bytes()
        .strip_prefix(b"--data-dir=")
        .map(|rest| OsString::from_vec(rest.to_vec()))
}

#[cfg(not(unix))]
fn strip_data_dir_prefix(arg: &OsString) -> Option<OsString> {
    arg.to_str()
        .and_then(|s| s.strip_prefix("--data-dir="))
        .map(OsString::from)
}

#[cfg(unix)]
fn starts_with_dash(arg: &OsString) -> bool {
    use std::os::unix::ffi::OsStrExt;
    arg.as_bytes().starts_with(b"-")
}

#[cfg(not(unix))]
fn starts_with_dash(arg: &OsString) -> bool {
    arg.to_string_lossy().starts_with('-')
}

/// The data folder of the server: the first argument (as a CLI launcher gives
/// it), else `$HELYX_DATA_DIR`, else `~/.helyx/sessions`.
pub fn resolve_data_dir(
    arg: Option<OsString>,
    env: Option<OsString>,
    home: Option<OsString>,
) -> Option<PathBuf> {
    let given =
        |value: Option<OsString>| value.filter(|value| !value.is_empty()).map(PathBuf::from);
    given(arg)
        .or_else(|| given(env))
        .or_else(|| given(home).map(|home| home.join(".helyx/sessions")))
}

/// The folder that the New Thread stage starts in: `$HELYX_INITIAL_CWD`, as
/// A CLI launcher sets it, else the current directory. A folder that is
/// not a directory, and the root that Finder launches an app in, are none.
pub fn resolve_initial_cwd() -> Option<PathBuf> {
    initial_cwd(
        std::env::var_os("HELYX_INITIAL_CWD"),
        std::env::current_dir().ok(),
    )
}

fn initial_cwd(env: Option<OsString>, current: Option<PathBuf>) -> Option<PathBuf> {
    let usable = |path: &PathBuf| path.is_dir() && path.parent().is_some();
    (env.filter(|value| !value.is_empty()).map(PathBuf::from))
        .filter(usable)
        .or_else(|| current.filter(usable))
}

/// The `PATH` of a login shell `shell`. An app that Finder or the Dock
/// launches gets the short `PATH` of launchd, without Homebrew or the tools
/// of the user. None when the shell fails or prints no usable `PATH`.
#[cfg(any(target_os = "macos", test))]
pub fn resolve_login_path(shell: &Path) -> Option<String> {
    let output = std::process::Command::new(shell)
        .args(["-l", "-c", "printf '%s' \"$PATH\""])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    login_path(&output.stdout)
}

#[cfg(any(target_os = "macos", test))]
fn login_path(stdout: &[u8]) -> Option<String> {
    let path = std::str::from_utf8(stdout).ok()?.trim();
    let usable =
        path.split(':').any(|dir| dir.starts_with('/')) && !path.contains(['\n', '\r', '\0']);
    usable.then(|| path.to_owned())
}

// ---------------------------------------------------------------------------
// Local server file
// ---------------------------------------------------------------------------

/// The server of the data folder `dir`, from `<dir>/server.json`: a regular
/// file of at most 4,096 bytes, a JSON object with `address` an IP address,
/// `port` from 1 to 65535, and `token` a string. Refuses a folder writable by
/// group or others.
pub fn read_local_server(dir: &Path) -> Result<Server, String> {
    let shown = dir.display();
    let meta = std::fs::metadata(dir).map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => "no server runs for the data folder".to_owned(),
        _ => format!("could not read the data folder {shown}: {e}"),
    })?;
    if !meta.is_dir() {
        return Err(format!("the data folder {shown} is not a directory"));
    }
    if writable_by_others(&meta) {
        return Err(format!(
            "other users can write the data folder {shown}; run chmod go-w on it"
        ));
    }
    let path = dir.join("server.json");
    let invalid = || "the server file is not valid".to_owned();
    let file_meta =
        std::fs::symlink_metadata(&path).map_err(|_| "no server runs for the data folder")?;
    if !file_meta.is_file() || file_meta.len() > MAX_SERVER_FILE_BYTES {
        return Err(invalid());
    }
    let mut text = String::new();
    let file = std::fs::File::open(&path).map_err(|_| invalid())?;
    file.take(MAX_SERVER_FILE_BYTES + 1)
        .read_to_string(&mut text)
        .map_err(|_| invalid())?;
    if text.len() as u64 > MAX_SERVER_FILE_BYTES {
        return Err(invalid());
    }
    parse_server(&text)
}

fn parse_server(text: &str) -> Result<Server, String> {
    let invalid = || "the server file is not valid".to_owned();
    let value: serde_json::Value = serde_json::from_str(text).map_err(|_| invalid())?;
    let raw_addr: std::net::IpAddr = value
        .get("address")
        .and_then(|v| v.as_str())
        .and_then(|s| s.parse().ok())
        .ok_or_else(invalid)?;
    let address = normalize_loopback(raw_addr)
        .ok_or_else(|| "the server address must be a local loopback address".to_owned())?;
    let port = value
        .get("port")
        .and_then(|v| v.as_u64())
        .and_then(|p| u16::try_from(p).ok())
        .filter(|port| *port != 0)
        .ok_or_else(invalid)?;
    let token = value
        .get("token")
        .and_then(|v| v.as_str())
        .ok_or_else(invalid)?;
    Ok(Server::local(address, port, token))
}

/// Only local loopback (or wildcard bind normalized to loopback) is accepted for
/// `server.json` so a local data directory can never silently point at a remote
/// host and inherit local auto-trust.
fn normalize_loopback(addr: std::net::IpAddr) -> Option<std::net::IpAddr> {
    match addr {
        std::net::IpAddr::V4(v4) if v4.is_loopback() => Some(std::net::IpAddr::V4(v4)),
        std::net::IpAddr::V4(v4) if v4.is_unspecified() => {
            Some(std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST))
        }
        std::net::IpAddr::V6(v6) if v6.is_loopback() => Some(std::net::IpAddr::V6(v6)),
        std::net::IpAddr::V6(v6) if v6.is_unspecified() => {
            Some(std::net::IpAddr::V6(std::net::Ipv6Addr::LOCALHOST))
        }
        _ => None,
    }
}

#[cfg(unix)]
fn writable_by_others(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o022 != 0
}

#[cfg(not(unix))]
fn writable_by_others(_meta: &std::fs::Metadata) -> bool {
    true
}

// ---------------------------------------------------------------------------
// Servers: local and paired remote
// ---------------------------------------------------------------------------

const PAIRINGS: &str = "pairings";
const TARGET_FILE: &str = "desktop_server.json";
const MAX_TARGET_BYTES: u64 = 1_024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum ServerTarget {
    Local,
    Paired { name: String },
}

impl ServerTarget {
    pub fn parse(kind: &str, name: Option<String>) -> Result<ServerTarget, String> {
        match (kind, name) {
            ("local", _) => Ok(ServerTarget::Local),
            ("paired", Some(name)) if name_ok(&name) => Ok(ServerTarget::Paired { name }),
            ("paired", _) => Err("a paired server needs a name of a-z, 0-9, and _".to_owned()),
            (other, _) => Err(format!("unknown server kind {other:?}")),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PairedServerView {
    pub name: String,
    pub address: String,
    pub pin: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum ActiveServerView {
    Local,
    Paired {
        name: String,
        address: String,
        pin: String,
    },
}

#[derive(Debug, Clone)]
pub enum Connect {
    Local(PathBuf),
    Paired { store: FileStore, name: String },
    Pairing { store: FileStore, server: Server },
}

#[derive(Debug)]
pub struct Servers {
    dir: PathBuf,
    target: ServerTarget,
    persist_target: bool,
    next_pairing_id: u64,
    pairing: Option<(u64, PairedServerView)>,
    paired: Vec<PairedServerView>,
}

impl Servers {
    pub fn new(dir: PathBuf) -> Servers {
        Servers {
            dir,
            target: ServerTarget::Local,
            persist_target: true,
            next_pairing_id: 0,
            pairing: None,
            paired: vec![],
        }
    }

    pub fn open(dir: PathBuf) -> Servers {
        let mut servers = Servers::new(dir);
        servers.target = read_target(&servers.dir);
        servers.refresh();
        if matches!(&servers.target, ServerTarget::Paired { name } if !servers.paired.iter().any(|s| &s.name == name))
        {
            servers.target = ServerTarget::Local;
        }
        servers
    }

    /// Opens in explicit local-target mode (used when `--data-dir` or
    /// `HELYX_DATA_DIR` was passed): always starts on `Local` and never reads
    /// or overwrites the global saved target file.
    pub fn open_local(dir: PathBuf) -> Servers {
        let mut servers = Servers::new(dir);
        servers.persist_target = false;
        servers.refresh();
        servers
    }

    pub fn store(&self) -> FileStore {
        FileStore::new(self.dir.join(PAIRINGS))
    }

    #[cfg(test)]
    pub fn target(&self) -> &ServerTarget {
        &self.target
    }

    pub fn paired(&self) -> &[PairedServerView] {
        &self.paired
    }

    #[cfg(test)]
    pub fn waits_for_save(&self) -> bool {
        self.pairing.is_some()
    }

    pub fn refresh(&mut self) {
        self.paired = list_paired(&self.store(), &self.dir.join(PAIRINGS));
    }

    /// Completes pairing only if `id` still matches the active pending pairing.
    /// Returns `Ok(true)` when persisted, `Ok(false)` when superseded/canceled.
    pub fn finish_pairing(&mut self, id: u64) -> Result<bool, String> {
        if !self.pairing.as_ref().is_some_and(|(cur, _)| *cur == id) {
            return Ok(false);
        }
        self.pairing = None;
        self.refresh();
        if self.persist_target {
            write_target(&self.dir, &self.target)?;
        }
        Ok(true)
    }

    pub fn active(&self) -> ActiveServerView {
        match &self.target {
            ServerTarget::Local => ActiveServerView::Local,
            ServerTarget::Paired { name } => {
                let found = (self
                    .paired
                    .iter()
                    .chain(self.pairing.as_ref().map(|(_, view)| view)))
                .find(|server| &server.name == name);
                ActiveServerView::Paired {
                    name: name.clone(),
                    address: found.map(|s| s.address.clone()).unwrap_or_default(),
                    pin: found.map(|s| s.pin.clone()).unwrap_or_default(),
                }
            }
        }
    }

    pub fn connect(&self, data_dir: &Path) -> Connect {
        match &self.target {
            ServerTarget::Local => Connect::Local(data_dir.to_path_buf()),
            ServerTarget::Paired { name } => Connect::Paired {
                store: self.store(),
                name: name.clone(),
            },
        }
    }

    pub fn select(&mut self, target: ServerTarget) -> Result<bool, String> {
        if let ServerTarget::Paired { name } = &target {
            self.refresh();
            if !self.paired.iter().any(|server| &server.name == name) {
                return Err(format!("no paired server is named {name}"));
            }
        }
        if target == self.target && self.pairing.is_none() {
            return Ok(false);
        }
        if self.persist_target {
            write_target(&self.dir, &target)?;
        }
        self.target = target;
        self.pairing = None;
        Ok(true)
    }

    pub fn begin_pairing(&mut self, link: &Link) -> (u64, PairedServerView) {
        self.next_pairing_id += 1;
        let id = self.next_pairing_id;
        let view = PairedServerView {
            name: link.name.clone(),
            address: address(&link.host, link.port),
            pin: link.pin.clone(),
        };
        self.target = ServerTarget::Paired {
            name: link.name.clone(),
        };
        self.pairing = Some((id, view.clone()));
        (id, view)
    }

    pub fn remove(&mut self, name: &str) -> Result<bool, String> {
        if !name_ok(name) {
            return Err(format!("no paired server is named {name}"));
        }
        let pending = (self.pairing.as_ref()).is_some_and(|(_, p)| p.name == name);
        let path = self.store().path(name);
        match std::fs::remove_file(&path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && pending => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return Err(format!("no paired server is named {name}"));
            }
            Err(e) => return Err(format!("could not remove {}: {e}", path.display())),
        }
        if pending {
            self.pairing = None;
        }
        self.refresh();
        let active = self.target
            == ServerTarget::Paired {
                name: name.to_owned(),
            };
        if active {
            self.target = ServerTarget::Local;
            if self.persist_target {
                write_target(&self.dir, &self.target)?;
            }
        }
        Ok(active)
    }
}

pub fn client_dir(home: Option<OsString>, data_dir: &Path) -> PathBuf {
    home.filter(|home| !home.is_empty()).map_or_else(
        || data_dir.to_path_buf(),
        |home| PathBuf::from(home).join(".helyx"),
    )
}

pub fn paired_server(store: &dyn Store, name: &str) -> Result<Server, String> {
    match store.load(name)? {
        Some(state) => Ok(Server::paired(state)),
        None => Err(format!(
            "the pairing {name} is not saved; pair this computer again"
        )),
    }
}

pub fn parse_pair_link(text: &str) -> Result<Link, String> {
    Link::parse_input(text).map_err(str::to_owned)
}

fn address(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

fn list_paired(store: &FileStore, folder: &Path) -> Vec<PairedServerView> {
    let Ok(entries) = std::fs::read_dir(folder) else {
        return vec![];
    };
    let mut paired: Vec<PairedServerView> = entries
        .filter_map(|entry| {
            let file = entry.ok()?.file_name();
            let name = file.to_str()?.strip_suffix(".json")?;
            let state = store.load(name).ok()??;
            Some(PairedServerView {
                name: state.name.clone(),
                address: address(&state.host, state.port),
                pin: state.pin.clone(),
            })
        })
        .collect();
    paired.sort_by(|a, b| a.name.cmp(&b.name));
    paired
}

fn read_target(dir: &Path) -> ServerTarget {
    let path = dir.join(TARGET_FILE);
    let Ok(file) = std::fs::File::open(path) else {
        return ServerTarget::Local;
    };
    let mut text = String::new();
    if file
        .take(MAX_TARGET_BYTES)
        .read_to_string(&mut text)
        .is_err()
    {
        return ServerTarget::Local;
    }
    match serde_json::from_str(&text) {
        Ok(ServerTarget::Paired { name }) if name_ok(&name) => ServerTarget::Paired { name },
        _ => ServerTarget::Local,
    }
}

fn write_target(dir: &Path, target: &ServerTarget) -> Result<(), String> {
    let path = dir.join(TARGET_FILE);
    let fail = |e: std::io::Error| format!("could not save {}: {e}", path.display());
    std::fs::create_dir_all(dir).map_err(fail)?;
    let temp = dir.join(format!(".{TARGET_FILE}.{}.tmp", std::process::id()));
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let bytes = serde_json::to_vec(target).expect("a target serializes");
    let written = options
        .open(&temp)
        .and_then(|mut file| file.write_all(&bytes))
        .and_then(|()| std::fs::rename(&temp, &path));
    if written.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    written.map_err(fail)
}

// ---------------------------------------------------------------------------
// Large pastes
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedPaste {
    pub path: String,
    pub bytes: usize,
    pub reference: String,
}

pub fn paste_dir(home: Option<OsString>) -> PathBuf {
    home.map_or_else(
        || std::env::temp_dir().join("helyx-pastes"),
        |home| PathBuf::from(home).join(".helyx/pastes"),
    )
}

pub fn save_large_paste(text: &str, dir: &Path) -> std::io::Result<SavedPaste> {
    make_private_dir(dir)?;
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    for n in 0u32.. {
        let path = match n {
            0 => dir.join(format!("paste-{nanos}.txt")),
            n => dir.join(format!("paste-{nanos}-{n}.txt")),
        };
        match options.open(&path) {
            Ok(mut file) => {
                file.write_all(text.as_bytes())?;
                let bytes = text.len();
                return Ok(SavedPaste {
                    reference: format!("@{} ({} KiB pasted)", path.display(), bytes.div_ceil(1024)),
                    path: path.display().to_string(),
                    bytes,
                });
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
    unreachable!("the suffixes of a paste name never run out")
}

fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    let mut builder = DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "helyx-desktop-test-{name}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        set_mode(&dir, 0o700);
        dir
    }

    fn set_mode(path: &Path, mode: u32) {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
        }
        let _ = (path, mode);
    }

    #[cfg(unix)]
    fn mode(path: &Path) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    #[test]
    fn host_paths_and_login_path() {
        let os = |s: &str| Some(OsString::from(s));
        for (label, got, want) in [
            (
                "arg",
                resolve_data_dir(os("/a"), os("/b"), os("/h")),
                Some(PathBuf::from("/a")),
            ),
            (
                "env",
                resolve_data_dir(os(""), os("/b"), os("/h")),
                Some(PathBuf::from("/b")),
            ),
            (
                "home",
                resolve_data_dir(None, None, os("/h")),
                Some(PathBuf::from("/h/.helyx/sessions")),
            ),
            ("none", resolve_data_dir(None, None, None), None),
        ] {
            assert_eq!(got, want, "{label}");
        }

        let dir = tmp("cwd");
        let other = tmp("cwd-other");
        assert_eq!(
            initial_cwd(Some(dir.clone().into()), Some(other.clone())),
            Some(dir.clone())
        );
        assert_eq!(
            initial_cwd(Some(dir.join("missing").into()), Some(other.clone())),
            Some(other.clone())
        );
        assert_eq!(
            initial_cwd(Some("".into()), Some(other.clone())),
            Some(other)
        );
        assert_eq!(initial_cwd(None, Some(PathBuf::from("/"))), None);

        assert_eq!(
            login_path(b"/opt/homebrew/bin:/usr/bin\n"),
            Some("/opt/homebrew/bin:/usr/bin".to_owned())
        );
        assert_eq!(login_path(b""), None);
        assert_eq!(login_path(b"motd\n/usr/bin"), None);

        assert_eq!(
            paste_dir(Some("/h".into())),
            PathBuf::from("/h/.helyx/pastes")
        );
        assert!(paste_dir(None).ends_with("helyx-pastes"));
        assert_eq!(
            client_dir(Some("/h".into()), Path::new("/d")),
            PathBuf::from("/h/.helyx")
        );
        assert_eq!(client_dir(None, Path::new("/d")), PathBuf::from("/d"));
    }

    #[cfg(unix)]
    #[test]
    fn the_login_path_comes_from_the_shell() {
        assert!(
            resolve_login_path(Path::new("/bin/sh"))
                .expect("a PATH")
                .contains('/')
        );
        assert_eq!(resolve_login_path(Path::new("/no/such/shell")), None);
    }

    #[test]
    fn local_server_file_parses_valid_and_refuses_bad_files_and_dirs() {
        let dir = tmp("server");
        for missing in [dir.join("missing"), dir.clone()] {
            assert_eq!(
                read_local_server(&missing).unwrap_err(),
                "no server runs for the data folder"
            );
        }
        std::fs::write(
            dir.join("server.json"),
            r#"{"address":"127.0.0.1","port":4000,"token":"t"}"#,
        )
        .unwrap();
        let server = read_local_server(&dir).expect("a server");
        let (address, port, token) = server.local_parts().expect("a local server");
        assert_eq!(
            (address.to_string(), port, token),
            ("127.0.0.1".into(), 4000, "t")
        );

        let oversized = " ".repeat(5_000);
        for text in [
            r#"{"address":"x","port":4000,"token":"t"}"#,
            r#"{"address":"127.0.0.1","port":0,"token":"t"}"#,
            r#"{"address":"127.0.0.1","port":70000,"token":"t"}"#,
            r#"{"address":"127.0.0.1","port":4000}"#,
            "not json",
            oversized.as_str(),
        ] {
            std::fs::write(dir.join("server.json"), text).unwrap();
            assert_eq!(
                read_local_server(&dir).unwrap_err(),
                "the server file is not valid"
            );
        }

        for text in [
            r#"{"address":"10.0.0.5","port":4000,"token":"t"}"#,
            r#"{"address":"203.0.113.10","port":4000,"token":"t"}"#,
            r#"{"address":"2001:db8::1","port":4000,"token":"t"}"#,
        ] {
            std::fs::write(dir.join("server.json"), text).unwrap();
            assert_eq!(
                read_local_server(&dir).unwrap_err(),
                "the server address must be a local loopback address"
            );
        }

        // Wildcard local binds normalize to loopback.
        for (raw, want) in [("0.0.0.0", "127.0.0.1"), ("::", "::1"), ("::1", "::1")] {
            std::fs::write(
                dir.join("server.json"),
                format!(r#"{{"address":"{raw}","port":4000,"token":"t"}}"#),
            )
            .unwrap();
            let srv = read_local_server(&dir).expect("loopback server");
            let (addr, _, _) = srv.local_parts().expect("local parts");
            assert_eq!(addr.to_string(), want, "{raw}");
        }
        #[cfg(unix)]
        {
            set_mode(&dir, 0o777);
            assert!(read_local_server(&dir).unwrap_err().contains("chmod go-w"));
            set_mode(&dir, 0o700);
        }
    }

    #[test]
    fn large_paste_writes_private_unique_files_and_hardens_existing_dir() {
        let dir = tmp("paste").join("pastes");
        let text = "x".repeat(40_000);
        let first = save_large_paste(&text, &dir).unwrap();
        let second = save_large_paste(&text, &dir).unwrap();
        assert_ne!(first.path, second.path);
        assert_eq!(first.bytes, 40_000);
        assert_eq!(first.reference, format!("@{} (40 KiB pasted)", first.path));
        assert_eq!(std::fs::read_to_string(&first.path).unwrap(), text);
        #[cfg(unix)]
        {
            assert_eq!(mode(&dir), 0o700);
            assert_eq!(mode(Path::new(&first.path)), 0o600);
            let open = tmp("paste-open");
            set_mode(&open, 0o755);
            save_large_paste("text", &open).unwrap();
            assert_eq!(mode(&open), 0o700);
        }
    }

    const LINK: &str = "helyx-pair:1:eyJhIjoiMTAwLjY0LjAuMjo0NDQzIiwidCI6InRvayIsInAiOiJBQUVDQXdRRkJnY0lDUW9MREEwT0R4QVJFaE1VRlJZWEdCa2FHeHdkSGg4IiwiayI6ImNsaWVudCIsIm4iOiJtYWNib29rIn0";
    const PIN: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

    fn save_pairing(servers: &Servers, name: &str, host: &str) {
        let state = helyx_client_net::State {
            host: host.into(),
            port: 4443,
            routes: vec![],
            pin: PIN.into(),
            name: name.into(),
            key: helyx_client_core::key::Key::generate(),
        };
        servers.store().save(&state, true).unwrap();
    }

    #[test]
    fn pair_link_and_server_target_parsing() {
        let raw = parse_pair_link(&format!("  {LINK}\n")).unwrap();
        assert_eq!(
            (raw.host.as_str(), raw.port, raw.name.as_str()),
            ("100.64.0.2", 4443, "macbook")
        );
        let encoded = LINK.replace(':', "%3A");
        assert_eq!(
            parse_pair_link(&format!("helyx://pair?v=1&link={encoded}")).unwrap(),
            raw
        );
        for (input, want) in [
            ("helyx://pair?x=1", "the URL has no link"),
            ("helyx://pair?link=%zz", "the link is not valid"),
            (
                "helyx-pair:2:abc",
                "the link does not start with helyx-pair:1:",
            ),
        ] {
            assert_eq!(parse_pair_link(input).unwrap_err(), want, "{input}");
        }

        assert_eq!(ServerTarget::parse("local", None), Ok(ServerTarget::Local));
        assert_eq!(
            ServerTarget::parse("paired", Some("vps".into())),
            Ok(ServerTarget::Paired { name: "vps".into() })
        );
        for (kind, name) in [
            ("paired", None),
            ("paired", Some("../x".into())),
            ("cloud", None),
        ] {
            assert!(ServerTarget::parse(kind, name).is_err(), "{kind}");
        }
    }

    #[test]
    fn servers_manage_pairings_switching_persistence_and_errors() {
        let dir = tmp("servers");
        let mut servers = Servers::open(dir.clone());
        assert_eq!(servers.target(), &ServerTarget::Local);
        assert!(servers.paired().is_empty());
        let vps = ServerTarget::Paired { name: "vps".into() };
        assert_eq!(
            servers.select(vps.clone()).unwrap_err(),
            "no paired server is named vps"
        );

        save_pairing(&servers, "vps", "fd7a::1");
        save_pairing(&servers, "box", "box.tail.net");
        assert_eq!(servers.select(vps.clone()), Ok(true));
        assert_eq!(servers.select(vps.clone()), Ok(false));
        assert_eq!(
            servers.active(),
            ActiveServerView::Paired {
                name: "vps".into(),
                address: "[fd7a::1]:4443".into(),
                pin: PIN.into(),
            }
        );
        let names: Vec<&str> = servers.paired().iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, ["box", "vps"]);
        #[cfg(unix)]
        {
            assert_eq!(mode(&dir.join("pairings")), 0o700);
            assert_eq!(mode(&dir.join("pairings/vps.json")), 0o600);
            assert_eq!(mode(&dir.join(TARGET_FILE)), 0o600);
        }
        assert!(
            matches!(servers.connect(Path::new("/d")), Connect::Paired { name, .. } if name == "vps")
        );

        let reopened = Servers::open(dir.clone());
        assert_eq!(reopened.target(), &vps);
        assert_eq!(reopened.paired().len(), 2);

        // Explicit local mode ignores persisted remote target and does not overwrite it.
        let mut local_only = Servers::open_local(dir.clone());
        assert_eq!(local_only.target(), &ServerTarget::Local);
        assert_eq!(local_only.paired().len(), 2);
        assert_eq!(local_only.select(vps.clone()), Ok(true));
        assert_eq!(local_only.select(ServerTarget::Local), Ok(true));
        assert_eq!(Servers::open(dir.clone()).target(), &vps);

        assert_eq!(servers.remove("box"), Ok(false));
        assert_eq!(servers.target(), &vps);
        assert_eq!(servers.remove("vps"), Ok(true));
        assert_eq!(servers.target(), &ServerTarget::Local);
        assert!(servers.paired().is_empty());
        assert!(servers.remove("vps").is_err());
        assert_eq!(Servers::open(dir).target(), &ServerTarget::Local);
        assert!(
            matches!(servers.connect(Path::new("/d")), Connect::Local(path) if path == Path::new("/d"))
        );

        let pdir = tmp("pairing");
        let mut pending = Servers::open(pdir.clone());
        let link = parse_pair_link(LINK).unwrap();
        let (first_id, view) = pending.begin_pairing(&link);
        assert_eq!(
            view,
            PairedServerView {
                name: "macbook".into(),
                address: "100.64.0.2:4443".into(),
                pin: PIN.into(),
            }
        );
        // A newer pairing supersedes an older callback so the old one cannot persist the new target.
        let (second_id, _) = pending.begin_pairing(&link);
        assert_ne!(first_id, second_id);
        assert_eq!(pending.finish_pairing(first_id), Ok(false));
        assert!(pending.waits_for_save());
        save_pairing(&pending, "macbook", "100.64.0.2");
        pending.refresh();
        assert!(pending.waits_for_save());
        assert_eq!(pending.finish_pairing(second_id), Ok(true));
        assert!(!pending.waits_for_save());
        assert_eq!(pending.paired().len(), 1);
        assert_eq!(
            Servers::open(pdir).target(),
            &ServerTarget::Paired {
                name: "macbook".into()
            }
        );

        let mut removed = Servers::open(tmp("pairing-removed"));
        let (removed_id, _) = removed.begin_pairing(&link);
        assert_eq!(removed.remove("macbook"), Ok(true));
        assert_eq!(removed.target(), &ServerTarget::Local);
        assert_eq!(removed.finish_pairing(removed_id), Ok(false));

        let bad_dir = tmp("bad-target");
        for text in [
            "not json",
            r#"{"kind":"paired"}"#,
            r#"{"kind":"paired","name":"../x"}"#,
            r#"{"kind":"cloud"}"#,
        ] {
            std::fs::write(bad_dir.join(TARGET_FILE), text).unwrap();
            assert_eq!(
                Servers::open(bad_dir.clone()).target(),
                &ServerTarget::Local,
                "{text}"
            );
        }

        let missing = Servers::new(tmp("missing"));
        assert_eq!(
            paired_server(&missing.store(), "vps").unwrap_err(),
            "the pairing vps is not saved; pair this computer again"
        );
    }

    #[test]
    fn parse_data_dir_arg_handles_flags_and_positional_paths() {
        let parse = |args: &[&str]| parse_data_dir_arg(args.iter().map(OsString::from));

        assert_eq!(parse(&["helyx-desktop"]), Ok(None));
        assert_eq!(parse(&["helyx-desktop", "-psn_0_12345"]), Ok(None));
        assert_eq!(
            parse(&["helyx-desktop", "-AppleLanguages", "(de)"]),
            Ok(None)
        );
        assert_eq!(
            parse(&["helyx-desktop", "/tmp/my-app"]),
            Ok(Some(OsString::from("/tmp/my-app")))
        );
        assert_eq!(
            parse(&["helyx-desktop", "--data-dir", "/tmp/my-app"]),
            Ok(Some(OsString::from("/tmp/my-app")))
        );
        assert_eq!(
            parse(&["helyx-desktop", "--data-dir=/tmp/my-app"]),
            Ok(Some(OsString::from("/tmp/my-app")))
        );
        assert_eq!(
            parse(&["helyx-desktop", "-psn_0_12345", "--data-dir", "/tmp/my-app"]),
            Ok(Some(OsString::from("/tmp/my-app")))
        );
        assert!(parse(&["helyx-desktop", "--data-dir"]).is_err());
        assert!(parse(&["helyx-desktop", "--data-dir="]).is_err());
        assert!(parse(&["helyx-desktop", "--data-dir", ""]).is_err());

        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStringExt;
            let raw = OsString::from_vec(b"--data-dir=/tmp/\xffdir".to_vec());
            assert_eq!(
                parse_data_dir_arg([OsString::from("helyx-desktop"), raw]),
                Ok(Some(OsString::from_vec(b"/tmp/\xffdir".to_vec())))
            );
        }
    }

    #[test]
    fn safe_boot_marker_is_consumed_once() {
        let dir = tmp("safe-boot-marker");
        assert!(!take_safe_boot_marker(&dir));
        write_safe_boot_marker(&dir).unwrap();
        assert!(take_safe_boot_marker(&dir));
        assert!(!take_safe_boot_marker(&dir));
    }
}
