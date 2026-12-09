//! Large Paste-to-File: a paste of `LARGE_PASTE_BYTES` or more does not go
//! into the composer. It goes to a file of its own in a private folder, and
//! the composer takes an `@<path>` reference to it, so the prompt stays
//! short and the agent reads the file.
//!
//! This module holds no GPUI: it is compiled and tested on every platform.

use std::fs::{DirBuilder, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

/// The size from which a paste goes to a file: 32 KiB.
pub const LARGE_PASTE_BYTES: usize = 32_768;

/// What became of a paste.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PasteOutcome {
    /// A paste under `LARGE_PASTE_BYTES`: its text goes into the composer.
    Inline(String),
    /// A large paste, written to `path`: `reference` goes into the composer.
    SavedFile {
        path: PathBuf,
        bytes: usize,
        reference: String,
    },
}

/// The folder of the paste files: `~/.helyx/pastes`, or a folder of the
/// temporary directory when no home is set.
pub fn default_dir() -> PathBuf {
    std::env::var_os("HOME").map_or_else(
        || std::env::temp_dir().join("helyx-pastes"),
        |home| PathBuf::from(home).join(".helyx/pastes"),
    )
}

/// The paste `text`: inline under `LARGE_PASTE_BYTES`, else a new file in
/// `paste_dir`. The folder is made with mode 0700 on Unix, and the file is
/// new, so a paste never writes over another file.
pub fn prepare_paste(text: String, paste_dir: &Path) -> std::io::Result<PasteOutcome> {
    if text.len() < LARGE_PASTE_BYTES {
        return Ok(PasteOutcome::Inline(text));
    }
    make_dir(paste_dir)?;
    let (path, mut file) = new_file(paste_dir)?;
    file.write_all(text.as_bytes())?;
    let bytes = text.len();
    Ok(PasteOutcome::SavedFile {
        reference: reference(&path, bytes),
        path,
        bytes,
    })
}

/// The text of the composer for a paste file: `@<path> (N KiB pasted)`.
pub fn reference(path: &Path, bytes: usize) -> String {
    format!("@{} ({} KiB pasted)", path.display(), bytes.div_ceil(1024))
}

fn make_dir(dir: &Path) -> std::io::Result<()> {
    let mut builder = DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(dir)
}

/// A new `paste-<nanos>.txt` file; a name that is taken gets a suffix.
fn new_file(dir: &Path) -> std::io::Result<(PathBuf, std::fs::File)> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    loop {
        let path = match NEXT.fetch_add(1, Ordering::Relaxed) {
            0 => dir.join(format!("paste-{nanos}.txt")),
            n => dir.join(format!("paste-{nanos}-{n}.txt")),
        };
        match options.open(&path) {
            Ok(file) => return Ok((path, file)),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A new empty folder under the temporary directory for one test.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "helyx-paste-test-{name}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("time")
                .as_nanos()
        ));
        drop(std::fs::remove_dir_all(&dir));
        dir
    }

    #[test]
    fn a_small_paste_stays_inline_and_writes_nothing() {
        let dir = scratch("small");
        let text = "x".repeat(LARGE_PASTE_BYTES - 1);
        let outcome = prepare_paste(text.clone(), &dir.join("pastes")).expect("paste");
        assert_eq!(outcome, PasteOutcome::Inline(text));
        assert!(!dir.exists());
    }

    #[test]
    fn a_large_paste_goes_to_a_new_private_file() {
        let dir = scratch("large");
        let pastes = dir.join("pastes");
        let text = "y".repeat(LARGE_PASTE_BYTES);
        let PasteOutcome::SavedFile {
            path,
            bytes,
            reference,
        } = prepare_paste(text.clone(), &pastes).expect("paste")
        else {
            panic!("a large paste goes to a file");
        };
        assert_eq!(bytes, LARGE_PASTE_BYTES);
        assert_eq!(path.parent(), Some(pastes.as_path()));
        let name = path.file_name().and_then(|n| n.to_str()).expect("name");
        assert!(
            name.starts_with("paste-") && name.ends_with(".txt"),
            "{name}"
        );
        assert_eq!(std::fs::read_to_string(&path).expect("read"), text);
        assert_eq!(reference, format!("@{} (32 KiB pasted)", path.display()));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&pastes)
                .expect("dir")
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o700);
        }
        // A second paste gets a file of its own.
        let PasteOutcome::SavedFile { path: second, .. } =
            prepare_paste(text, &pastes).expect("paste")
        else {
            panic!("a large paste goes to a file");
        };
        assert_ne!(second, path);
        std::fs::remove_dir_all(&dir).expect("clean up");
    }

    #[test]
    fn the_reference_rounds_kibibytes_up() {
        let path = Path::new("/p/paste-1.txt");
        assert_eq!(reference(path, 32_768), "@/p/paste-1.txt (32 KiB pasted)");
        assert_eq!(reference(path, 32_769), "@/p/paste-1.txt (33 KiB pasted)");
    }
}
