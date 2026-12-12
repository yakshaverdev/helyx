//! The network thread of the active server, and the switch to another one.
//! A switch ends the thread as the `Drop` of the connection of
//! `clients/rust/ffi` does: a wake-up, then the closed channel, then a join,
//! so no two threads write `Shared`. It holds no Tauri type.

use crate::state::{Connect, paired_server, read_local_server};
use helyx_client_net::{Command, Shared, became_active};
use std::sync::mpsc::{Receiver, Sender, SyncSender, channel};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;

/// The thread of one server at a time, its commands, and the state it shares.
pub struct Network {
    shared: Arc<Mutex<Shared>>,
    commands: Mutex<Sender<Command>>,
    thread: Mutex<Option<JoinHandle<()>>>,
    /// Takes one wake-up of the pump for each change.
    changed: SyncSender<()>,
}

impl Network {
    /// Starts the thread of `connect`.
    pub fn start(connect: Connect, changed: SyncSender<()>) -> Network {
        let shared = Arc::new(Mutex::new(Shared::new()));
        let (commands, thread) = spawn(connect, shared.clone(), changed.clone());
        Network {
            shared,
            commands: Mutex::new(commands),
            thread: Mutex::new(Some(thread)),
            changed,
        }
    }

    pub fn shared(&self) -> MutexGuard<'_, Shared> {
        self.shared.lock().unwrap()
    }

    pub fn send(&self, command: Command) -> Result<(), String> {
        (self.commands.lock().unwrap().send(command))
            .map_err(|_| "the network thread stopped".to_owned())
    }

    /// Ends the thread, runs `reset` while no thread runs, and starts the
    /// thread of `connect`. The pump then reads the new state.
    pub fn switch(&self, connect: Connect, reset: impl FnOnce()) {
        let mut thread = self.thread.lock().unwrap();
        let (commands, next) = {
            // The new channel takes the commands of the host from now on; the
            // thread reads them once it starts.
            let (sender, receive) = channel();
            let old = std::mem::replace(&mut *self.commands.lock().unwrap(), sender.clone());
            became_active(&old);
            drop(old);
            (sender, receive)
        };
        if let Some(old) = thread.take() {
            let _ = old.join();
        }
        reset();
        *thread = Some(run(
            connect,
            self.shared.clone(),
            commands,
            next,
            self.changed.clone(),
        ));
        let _ = self.changed.try_send(());
    }
}

/// A new channel and the thread of `connect` on it.
fn spawn(
    connect: Connect,
    shared: Arc<Mutex<Shared>>,
    changed: SyncSender<()>,
) -> (Sender<Command>, JoinHandle<()>) {
    let (commands, receive) = channel();
    let thread = run(connect, shared, commands.clone(), receive, changed);
    (commands, thread)
}

/// Runs the network layer on the server of `connect` until the channel of
/// `commands` closes. The saved sessions of the sidebar are asked once; the
/// thread keeps them.
fn run(
    connect: Connect,
    shared: Arc<Mutex<Shared>>,
    commands: Sender<Command>,
    receive: Receiver<Command>,
    changed: SyncSender<()>,
) -> JoinHandle<()> {
    let _ = commands.send(Command::Saved { after: None });
    std::thread::spawn(move || {
        // One slot: a change that finds it full is in the next read anyway.
        let notify = move || {
            let _ = changed.try_send(());
        };
        let line = match connect {
            // The server file is read again before each connection, so a
            // server that restarted at another port and with another token is
            // found.
            Connect::Local(data_dir) => {
                let source = move || read_local_server(&data_dir);
                helyx_client_net::run(&source, None, &shared, &receive, &notify)
            }
            Connect::Paired { store, name } => {
                let saved = store.clone();
                let source = move || paired_server(&saved, &name);
                helyx_client_net::run(&source, Some(&store), &shared, &receive, &notify)
            }
            // The pairing keeps its server: its state is saved at the welcome
            // of the first connection, and the later ones carry the key.
            Connect::Pairing { store, server } => {
                let source = move || Ok::<_, String>(server.clone());
                helyx_client_net::run(&source, Some(&store), &shared, &receive, &notify)
            }
        };
        eprintln!("helyx-code: the network thread ended: {line}");
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::sync_channel;
    use std::time::{Duration, Instant};

    /// Waits for the line of the connection to be `line`.
    fn wait_for_line(network: &Network, line: &str) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while network.shared().line != line {
            assert!(
                Instant::now() < deadline,
                "the line stays {:?}",
                network.shared().line
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn a_switch_ends_the_thread_and_starts_one_on_the_new_server() {
        let (changed, _changes) = sync_channel(1);
        let network = Network::start(Connect::Local("/no/helyx/a".into()), changed);
        wait_for_line(&network, "no server runs for the data folder");

        let mut reset = false;
        network.switch(Connect::Local("/no/helyx/b".into()), || {
            *network.shared() = Shared::new();
            reset = true;
        });
        assert!(reset);
        wait_for_line(&network, "no server runs for the data folder");
        assert_eq!(network.send(Command::Live), Ok(()));
    }
}
