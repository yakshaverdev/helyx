//! Persisted state for a paired client (host, port, certificate pin, peer name,
//! and Ed25519 key), stored behind the `Store` trait. The built-in file store
//! writes `<home>/.helyx/clients/<name>.json` with mode `0600` inside a `0700`
//! directory.

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use helyx_client_core::json::{Json, decode};
use helyx_client_core::key::{Key, SEED_BYTES};
use helyx_client_core::link::{MAX_ROUTES, name_ok, parse_address, pin_ok};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

/// The bytes of a state file: the five fields of a state, with a margin.
pub const MAX_STATE_BYTES: u64 = 4_096;
/// The mode of the state file: the user reads and writes it.
#[cfg(unix)]
const FILE_MODE: u32 = 0o600;
/// The mode of the folder of the state files.
#[cfg(unix)]
const FOLDER_MODE: u32 = 0o700;
/// The attempts to make the temp file of a write.
const TEMP_TRIES: u64 = 3;

/// What a pairing saves: the server, optional fallback routes, the pin of its
/// certificate, the name of the peer, and the key that the pairing made.
/// `Debug` holds no key byte.
#[derive(Clone, PartialEq, Eq)]
pub struct State {
    /// The host that the link carried: a DNS name or an IP address.
    pub host: String,
    pub port: u16,
    /// Optional fallback routes to try when the primary address is unreachable.
    pub routes: Vec<(String, u16)>,
    /// The pin of the server's certificate.
    pub pin: String,
    pub name: String,
    pub key: Key,
}

impl State {
    /// The bytes of the saved file: a JSON object with every field.
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut fields = vec![
            ("host".to_owned(), Json::String(self.host.clone())),
            (
                "key".to_owned(),
                Json::String(URL_SAFE_NO_PAD.encode(self.key.seed())),
            ),
            ("name".to_owned(), Json::String(self.name.clone())),
            ("pin".to_owned(), Json::String(self.pin.clone())),
            ("port".to_owned(), Json::from(u64::from(self.port))),
        ];
        if !self.routes.is_empty() {
            let items = self
                .routes
                .iter()
                .take(MAX_ROUTES)
                .map(|(h, p)| Json::String(format_route(h, *p)))
                .collect();
            fields.push(("routes".to_owned(), Json::Array(items)));
        }
        Json::Object(fields).encode().into_bytes()
    }

    /// The state of `text`, or none when a field is missing, is of the wrong
    /// type, or is out of its bound.
    pub fn from_bytes(text: &str) -> Option<State> {
        let value = decode(text).ok()?;
        let host = string(&value, "host")?;
        if host.is_empty() {
            return None;
        }
        let port = value.get("port").and_then(Json::as_u64)?;
        if !(1..=65_535).contains(&port) {
            return None;
        }
        let port = port as u16;
        let pin = string(&value, "pin")?;
        if !pin_ok(pin) {
            return None;
        }
        let name = string(&value, "name")?;
        if !name_ok(name) {
            return None;
        }
        let seed = URL_SAFE_NO_PAD.decode(string(&value, "key")?).ok()?;
        let seed: [u8; SEED_BYTES] = seed.try_into().ok()?;
        let routes = parse_state_routes(&value, host, port)?;
        Some(State {
            host: host.to_owned(),
            port,
            routes,
            pin: pin.to_owned(),
            name: name.to_owned(),
            key: Key::from_seed(seed)?,
        })
    }
}

fn format_route(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

fn parse_state_routes(
    value: &Json,
    primary_host: &str,
    primary_port: u16,
) -> Option<Vec<(String, u16)>> {
    let Some(raw_routes) = value.get("routes") else {
        return Some(Vec::new());
    };
    let items = raw_routes.as_array()?;
    let primary = parse_address(&format_route(primary_host, primary_port))
        .unwrap_or_else(|_| (primary_host.to_ascii_lowercase(), primary_port));
    let mut routes = Vec::new();
    for item in items.iter().take(MAX_ROUTES) {
        let text = item.as_str()?;
        let (host, port) = parse_address(text).ok()?;
        if (host.as_str(), port) != (primary.0.as_str(), primary.1)
            && !routes.iter().any(|(h, p)| h == &host && *p == port)
        {
            routes.push((host, port));
        }
    }
    Some(routes)
}

impl std::fmt::Debug for State {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "State({}:{}, {})", self.host, self.port, self.name)
    }
}

/// Where the state of a paired client is saved and read. A keychain store
/// implements the same two functions; this build has the file store only.
pub trait Store: Send + Sync {
    /// Saves the state of a pairing. `replace` says that the save is of a new
    /// pairing of the name, so a state of that name may be replaced; a save
    /// without it leaves an existing state as it is.
    fn save(&self, state: &State, replace: bool) -> Result<(), String>;
    /// The state saved for `name`, or none when there is none.
    fn load(&self, name: &str) -> Result<Option<State>, String>;
}

/// The state files of `<home>/.helyx/clients`.
#[derive(Debug, Clone)]
pub struct FileStore {
    folder: PathBuf,
}

impl FileStore {
    /// The store of `folder`.
    pub fn new(folder: impl Into<PathBuf>) -> FileStore {
        FileStore {
            folder: folder.into(),
        }
    }

    /// The store of the default folder, `~/.helyx/clients`, or none when the
    /// home folder is not known.
    pub fn default_store() -> Option<FileStore> {
        std::env::var_os("HOME")
            .map(|home| FileStore::new(PathBuf::from(home).join(".helyx/clients")))
    }

    /// The file of the state of `name`.
    pub fn path(&self, name: &str) -> PathBuf {
        self.folder.join(format!("{name}.json"))
    }

    /// Makes the folder, with mode 0700.
    fn folder(&self) -> Result<(), String> {
        let folder = &self.folder;
        std::fs::create_dir_all(folder)
            .map_err(|e| format!("could not make the folder {}: {e}", folder.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(folder, std::fs::Permissions::from_mode(FOLDER_MODE))
                .map_err(|e| format!("could not set the mode of {}: {e}", folder.display()))?;
        }
        Ok(())
    }
}

impl Store for FileStore {
    fn save(&self, state: &State, replace: bool) -> Result<(), String> {
        if !name_ok(&state.name) {
            return Err("the state name is not 1 to 64 bytes of a-z, 0-9, and _".into());
        }
        let path = self.path(&state.name);
        if !replace && path.exists() {
            return Err(format!(
                "the state file {} exists; pair again to replace it",
                path.display()
            ));
        }
        self.folder()?;
        let bytes = state.to_bytes();
        let (mut file, temp_path) = self.temp(&path)?;
        if let Err(e) = file.write_all(&bytes).and_then(|()| file.sync_all()) {
            let _ = std::fs::remove_file(&temp_path);
            return Err(format!(
                "could not write the state file {}: {e}",
                path.display()
            ));
        }
        // A rename leaves the old file or the new one, never a half of each.
        std::fs::rename(&temp_path, &path).map_err(|e| {
            let _ = std::fs::remove_file(&temp_path);
            format!("could not save the state file {}: {e}", path.display())
        })
    }

    fn load(&self, name: &str) -> Result<Option<State>, String> {
        if !name_ok(name) {
            return Ok(None);
        }
        let path = self.path(name);
        let shown = path.display();
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("could not read the state file {shown}: {e}")),
        };
        if meta.file_type().is_symlink() {
            return Err(format!("the state file {shown} is a symlink"));
        }
        if !meta.is_file() {
            return Err(format!("the state file {shown} is not a regular file"));
        }
        if meta.len() > MAX_STATE_BYTES {
            return Err(over(&shown));
        }
        mode_ok(&meta, &shown)?;
        let mut text = String::new();
        let file = std::fs::File::open(&path)
            .map_err(|e| format!("could not read the state file {shown}: {e}"))?;
        // The file can grow between the stat and the read.
        file.take(MAX_STATE_BYTES + 1)
            .read_to_string(&mut text)
            .map_err(|_| format!("the state file {shown} is not valid"))?;
        if text.len() as u64 > MAX_STATE_BYTES {
            return Err(over(&shown));
        }
        State::from_bytes(&text)
            .map(Some)
            .ok_or_else(|| format!("the state file {shown} is not valid"))
    }
}

impl FileStore {
    /// Creates a new temp file for an atomic save, refusing to follow an
    /// existing link at its name.
    fn temp(&self, path: &Path) -> Result<(std::fs::File, PathBuf), String> {
        let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("state");
        for try_ in 0..TEMP_TRIES {
            let temp = self
                .folder
                .join(format!(".{name}.{}.{try_}.tmp", std::process::id()));
            let mut options = std::fs::OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                options.mode(FILE_MODE);
            }
            match options.open(&temp) {
                Ok(file) => return Ok((file, temp)),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => {
                    return Err(format!(
                        "could not make the temp file {}: {e}",
                        temp.display()
                    ));
                }
            }
        }
        Err(format!(
            "could not make the temp file of {}",
            path.display()
        ))
    }
}

fn over(shown: &std::path::Display<'_>) -> String {
    format!("the state file {shown} is over its size")
}

#[cfg(unix)]
fn mode_ok(meta: &std::fs::Metadata, shown: &std::path::Display<'_>) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    if meta.permissions().mode() & 0o077 != 0 {
        return Err(format!(
            "the state file {shown} is readable by other users; run chmod 600 on it"
        ));
    }
    Ok(())
}

// No mode to check: refused, so no unchecked file passes.
#[cfg(not(unix))]
fn mode_ok(_meta: &std::fs::Metadata, shown: &std::path::Display<'_>) -> Result<(), String> {
    Err(format!(
        "the state file {shown} has no mode to check on this platform"
    ))
}

fn string<'a>(value: &'a Json, key: &'static str) -> Option<&'a str> {
    value.get(key).and_then(Json::as_str)
}
