# Helyx Code (`apps/coding_agent`)

The Helyx coding agent product: headless WebSocket server (`helyx serve`), desktop app launcher (`helyx code`), remote pairing (`helyx pair`), one-shot print mode (`helyx -p`), and direct session listing (`helyx --list`).

## Install

Build and install from the repository root:

```sh
(cd apps/coding_agent && mix deps.get && mix helyx.install)
```

This builds a release into `~/.helyx/releases/<commit>`, points `~/.helyx/current` at it, and installs `~/.local/bin/helyx-code-cli` (plus a `~/.local/bin/helyx` compatibility shim if standalone `helyx_cli` is not on `PATH`). Active VM leases (`.helyx-lease-<pid>`) keep running builds on disk while older unheld releases are pruned. Pass `--prefix DIR` or `--bin-dir DIR` to override paths.

## Run

```sh
helyx code [directory]                    # open Helyx Code desktop app on the server
helyx --list [--all] [directory]          # list saved sessions directly from helyx.db
helyx --version                           # version and commit of the installed build
helyx --help                              # usage, flags, and exit codes
```

`mix helyx` inside `apps/coding_agent` runs the same commands directly from source.

## Print mode

```sh
helyx -p "fix the failing test"           # answer on stdout
helyx --session <id> -p "follow up"       # prompt an existing session
helyx --resume -p "continue"              # continue the newest session in this folder
cat log | helyx -p "why does this fail"   # piped stdin joins the prompt (up to 1 MiB)
```

`-p` connects to the server over WebSocket (starting `helyx serve` automatically when installed), writes only the answer to stdout, and sends session id, notices, and errors to stderr. Exit codes: `0` success, `1` error/abort/token-limit, `143` SIGTERM, `129` SIGHUP.

## Server & remote pairing

```sh
helyx serve                               # 127.0.0.1 on an OS-assigned port
helyx serve --host 0.0.0.0 --port 4040    # bind another address explicitly
helyx serve --public host:port            # second listener with built-in TLS for paired clients
helyx pair --client name                  # mint a one-time pairing link
```

`helyx serve` runs the WebSocket server (see `docs/wire-protocol.md` and `docs/pairing.md`), locks the data directory (`~/.helyx/sessions`), and writes `server.json` (`0600`) with address, port, fresh token, protocol version, and pid.
