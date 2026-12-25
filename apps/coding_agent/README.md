# Coding agent

The Helyx coding agent product: the `helyx` headless server (`helyx serve`), desktop app launcher (`helyx code`), remote pairing (`helyx pair`), one-shot print mode (`helyx -p`), and direct session listing (`helyx --list`). The design is in `docs/features/coding-agent.md`, `docs/features/serve.md`, and `docs/features/print-mode.md`.

## Install

Install the current checkout once, from the repository root:

```sh
(cd apps/coding_agent && mix deps.get && mix helyx.install)
```

The install builds a release into `~/.helyx/releases/<commit>`, points `~/.helyx/current` at it, and writes the launcher `~/.local/bin/helyx`. It keeps the build `current` pointed at before and every build held by a live VM lease (`.helyx-lease-<pid>`), deleting older unheld builds. A running server or session keeps its build on disk for as long as its VM is alive. Edits to the source do not change the installed build until you install again. `--prefix DIR` and `--bin-dir DIR` change the two folders.

If `~/.local/bin` is not on your `PATH`, add it, for example with `export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`. Without it, the shell does not find `helyx`.

## Run

```sh
helyx code [directory]                    # open Helyx Code (desktop app) on the server
helyx --list [--all] [directory]          # list saved sessions directly from helyx.db
helyx --version                           # the version and the commit of the build
helyx --help                              # the usage, the switches, and the exit statuses
```

`directory` defaults to the current folder. `--list` reads saved sessions directly from `~/.helyx/sessions/helyx.db` newest first (`--all` lists every folder) without starting a server. `mix helyx` in `apps/coding_agent` takes the same arguments and runs the source tree. The design is in `docs/features/local-release.md`.

## Print mode

```sh
helyx -p "fix the failing test"           # the answer on stdout
helyx --session <id> -p "follow up"       # one more prompt in an existing session
helyx --resume -p "continue"              # continue the newest session of the folder
cat log | helyx -p "why does this fail"   # piped input joins the prompt, at most 1 MiB
```

`-p` attaches to the server over WebSocket (starting `helyx serve` in the background when installed, or in this VM under `mix helyx`) and runs one prompt, in a new session, or with `--resume` or `--session <id>` in the session they pick. stdout holds only the answer. The session id, notices, and errors go to stderr. The status is 0 for a normal end, 1 for a failed or aborted turn or an answer cut at the token limit, 143 on SIGTERM, and 129 on SIGHUP. Helyx has no timeout of its own; use `timeout`. The design is in `docs/features/print-mode.md`.

## Server

```sh
helyx serve                               # 127.0.0.1 and a port that the OS picks
helyx serve --host 0.0.0.0 --port 4040    # another address needs the explicit --host
helyx serve --public host:port            # second listener with built-in TLS for paired clients
helyx pair --client name                  # mint a one-time pairing link for a remote client app
```

`helyx serve` runs the agent as a WebSocket server (`docs/features/wire-protocol.md`) until SIGINT, SIGTERM, or SIGHUP (a signal that was ignored at its start, as under `nohup`, stays ignored), then stops Core, and the sessions stay saved. `mix helyx serve`, with no launcher, stops in order only at SIGTERM. One server runs for each data folder (`~/.helyx/sessions`): a second `helyx serve` exits 1 and names the address of the first. When it is ready, the server prints its address and writes `server.json`, mode 0600, with its address, port, token, protocol number, and pid. Each start makes a new token. For remote access, pass `--public host:port` to start a second listener with built-in TLS and pair remote clients or peers with one-time links from `helyx pair`. The design is in `docs/features/serve.md`.
