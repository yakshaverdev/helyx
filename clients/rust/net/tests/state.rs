//! The state file of a paired client: the mode of the file and its folder,
//! the checks of a read, and the write that never replaces a state without a
//! new pairing.

use helyx_client_core::key::Key;
use helyx_client_net as net;
use net::state::{FileStore, MAX_STATE_BYTES, State, Store};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

/// A fresh temporary folder with a `clients` directory, removed on drop.
struct Sandbox {
    dir: PathBuf,
    store: FileStore,
}

impl Sandbox {
    #[track_caller]
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("helyx-state-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let clients = dir.join("clients");
        std::fs::create_dir_all(&clients).unwrap();
        Self {
            store: FileStore::new(clients),
            dir,
        }
    }

    #[track_caller]
    fn load_err(&self, name: &str, needles: &[&str], label: &str) {
        let err = match self.store.load(name) {
            Err(err) => err,
            Ok(got) => panic!("{label}: expected error, got {got:?}"),
        };
        for needle in needles {
            assert!(err.contains(needle), "{label}: `{needle}` not in `{err}`");
        }
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[track_caller]
fn state(name: &str) -> State {
    net::stub::state(4_000, name, Key::generate())
}

#[track_caller]
fn mode(path: &Path) -> u32 {
    std::fs::metadata(path).unwrap().permissions().mode() & 0o777
}

#[track_caller]
fn set_mode(path: &Path, file_mode: u32) {
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(file_mode)).unwrap();
}

#[test]
fn save_round_trips_modes_and_replace() {
    let sb = Sandbox::new("lifecycle");
    assert!(sb.store.load("phone").unwrap().is_none());

    let first = state("phone");
    sb.store.save(&first, true).unwrap();
    assert_eq!(mode(&sb.store.path("phone")), 0o600);
    assert_eq!(mode(&sb.dir.join("clients")), 0o700);
    let loaded = sb.store.load("phone").unwrap().expect("the state");
    assert_eq!(
        (loaded.host.as_str(), loaded.port, loaded.name.as_str()),
        ("127.0.0.1", 4_000, "phone")
    );
    assert_eq!(loaded.pin, net::stub::pin());
    assert_eq!(loaded.key.public_key(), first.key.public_key());

    // A second write without a new pairing fails and keeps the first state.
    let second = state("phone");
    let err = sb.store.save(&second, false).unwrap_err();
    assert!(err.contains("pair again"), "{err}");
    let kept = sb.store.load("phone").unwrap().unwrap();
    assert_eq!(kept.key.public_key(), first.key.public_key());
    assert_ne!(kept.key.public_key(), second.key.public_key());

    // A new pairing replaces it, preserving persisted fallback routes.
    let mut second = state("phone");
    second.routes = vec![
        ("100.64.1.2".to_owned(), 4_000),
        ("fd7a:115c:a1e0::1".to_owned(), 4_000),
    ];
    sb.store.save(&second, true).unwrap();
    let replaced = sb.store.load("phone").unwrap().unwrap();
    assert_eq!(replaced.key.public_key(), second.key.public_key());
    assert_eq!(replaced.routes, second.routes);

    // Legacy state files without "routes" still load with empty routes.
    let legacy = String::from_utf8(first.to_bytes()).unwrap();
    assert!(!legacy.contains("\"routes\""));
    assert_eq!(State::from_bytes(&legacy).unwrap().routes, Vec::new());
}

#[test]
fn refuses_unsafe_paths_and_modes() {
    let sym = Sandbox::new("symlink");
    let target = sym.dir.join("elsewhere.json");
    std::fs::write(&target, state("phone").to_bytes()).unwrap();
    set_mode(&target, 0o600);
    std::os::unix::fs::symlink(&target, sym.store.path("phone")).unwrap();
    sym.load_err("phone", &["is a symlink", "phone.json"], "symlink");

    let dir = Sandbox::new("non-regular");
    std::fs::create_dir(dir.store.path("phone")).unwrap();
    dir.load_err("phone", &["is not a regular file"], "directory");

    let loose = Sandbox::new("loose");
    loose.store.save(&state("phone"), true).unwrap();
    let path = loose.store.path("phone");
    for m in [0o644, 0o640, 0o604] {
        set_mode(&path, m);
        loose.load_err(
            "phone",
            &["readable by other users", "phone.json"],
            &format!("{m:#o}"),
        );
    }
}

#[test]
fn refuses_malformed_and_oversized_files() {
    let sb = Sandbox::new("broken");
    let path = sb.store.path("phone");
    let good = String::from_utf8(state("phone").to_bytes()).unwrap();
    let over = format!("{good}{}", " ".repeat(MAX_STATE_BYTES as usize));
    for (label, text, want) in [
        ("cut", good[..good.len() / 2].to_owned(), "is not valid"),
        (
            "missing pin",
            good.replace("\"pin\":", "\"pinn\":"),
            "is not valid",
        ),
        (
            "port zero",
            good.replace("\"port\":4000", "\"port\":0"),
            "is not valid",
        ),
        (
            "bad name",
            good.replace("\"name\":\"phone\"", "\"name\":\"Phone\""),
            "is not valid",
        ),
        ("oversized", over, "is over its size"),
    ] {
        std::fs::write(&path, text).unwrap();
        set_mode(&path, 0o600);
        sb.load_err("phone", &[want], label);
    }
}
