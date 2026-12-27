# `helyx_cli`

Standalone, zero-dependency CLI for scaffolding new Helyx products (`helyx new`) independently of Helyx Code (#933).

## Build and install locally

```bash
cd cli
MIX_ENV=prod mix escript.build
MIX_ENV=prod mix escript.install
```

*(Using `MIX_ENV=prod` builds with zero dependencies fetched.)*

Ensure `~/.mix/escripts` is on your `PATH`, then run:

```bash
helyx new fieldnotes
```

To test against a local checkout of this repository before `helyx` and `helyx_plugins` are published to Hex:

```bash
helyx new fieldnotes --helyx-path /path/to/helyx
cd fieldnotes
mix deps.get
mix test
mix run --no-halt
```
