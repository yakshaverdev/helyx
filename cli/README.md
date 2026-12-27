# `helyx_cli`

Standalone, zero-dependency CLI for creating and controlling Helyx products (`helyx new`, `helyx status`, `helyx reload`, `helyx safe-mode`, `helyx guide`, `helyx mcp`) independently of Helyx Code.

## Build and install locally

```bash
cd cli
MIX_ENV=prod mix escript.build
MIX_ENV=prod mix escript.install --force
```

*(Using `MIX_ENV=prod` builds with zero dependencies fetched.)*

Ensure `~/.mix/escripts` is on your `PATH`, then scaffold and run a product:

```bash
helyx new fieldnotes --helyx-path /path/to/helyx
cd fieldnotes
mix deps.get
mix test
mix run --no-halt
```

## Inspect and reload a running product

From the product checkout (or with `--product <name>` / `--data-dir <dir>`):

```bash
helyx status --json
helyx reload --json
helyx safe-mode enter
helyx safe-mode exit
helyx guide extend
```

## Connect via MCP (Claude Code, Codex, Cursor, Claude Desktop)

`helyx mcp` runs a stdio MCP server backed by the product's authenticated loopback `/control` endpoint and follows `server.json` across restarts:

```bash
# Claude Code
claude mcp add fieldnotes -- helyx mcp --product fieldnotes

# Codex
codex mcp add fieldnotes -- helyx mcp --product fieldnotes
```
