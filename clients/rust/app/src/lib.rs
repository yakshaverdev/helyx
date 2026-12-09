//! The parts of the desktop app: the composer, the ask, the input of the
//! window, the settings, the slots of the bare shell, and the Diff & Git
//! drawer. The network layer is the shared crate
//! `helyx_client_net` (`docs/features/client-kit.md`, "The network layer").

pub mod ask;
pub mod cli;
pub mod composer;
pub mod controls;
pub mod diff_drawer;
pub mod input;
pub mod records;
pub use helyx_client_net as net;
#[cfg(target_os = "macos")]
pub mod notify;
pub mod settings;
pub mod shell;
pub mod triage;
