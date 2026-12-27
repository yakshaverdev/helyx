# `helyx_cli`

Standalone, zero-dependency CLI for creating and controlling Helyx products (`helyx new`, `helyx status`, `helyx reload`, `helyx safe-mode`, `helyx guide`, `helyx ops`, `helyx op`, `helyx mcp`) independently of Helyx Code.

## Build and install locally

```bash
cd cli
MIX_ENV=prod mix escript.build
MIX_ENV=prod mix escript.install --force
```

*(Using `MIX_ENV=prod` builds with zero dependencies fetched.)*

Ensure your escripts directory (or a symlink in `~/.local/bin/helyx`) is on `PATH`, then scaffold and run a product:

```bash
helyx new fieldnotes
cd fieldnotes
mix deps.get
mix test
mix run --no-halt
```

Generated products include `.tool-versions` (`erlang 28.5.0.6` / `elixir 1.20.5-otp-28`) and pull `:helyx` / `:helyx_plugins` from `yakshaverdev/helyx` on GitHub (`--helyx-ref <ref>` pins a tag or commit SHA, or `--helyx-path <dir>` uses a local checkout).

## Inspect, reload, and invoke product ops

From the product checkout (or with `--product <name>` / `--data-dir <dir>`):

```bash
helyx status --json
helyx reload --json
helyx safe-mode enter
helyx safe-mode exit
helyx guide extend
helyx ops --json
helyx op items.list '{}'
```

## Connect via MCP (Claude Code, Codex, Cursor, Claude Desktop)

`helyx mcp` runs a thin **2-tool progressive stdio MCP server** (`helyx_discover` + `helyx_run`) that can scaffold new products (`action: "new"`), inspect/reload running products, read guides, and discover + invoke any running product's live `wire_extensions` ops:

```bash
# Claude Code (user scope so it works in any directory)
claude mcp add -s user helyx -- helyx mcp

# Codex
codex mcp add helyx -- helyx mcp
```
