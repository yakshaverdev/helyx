# Extending a Helyx Product (Tools, Hooks, Children, and Tests)

Product-owned plugins and OTP children are declared on your product's root module (`lib/<app>.ex`) via `plugins/0` and `children/0`. Keep all product modules under your product's namespace (never `Helyx.*`).

## 1. Add a `Helyx.Tool`

```elixir
defmodule MyProduct.Tools.FollowUps do
  @moduledoc "List pending follow-ups for a contact."

  @behaviour Helyx.Tool

  @impl true
  def name, do: "follow_ups_list"

  @impl true
  def concurrent?, do: true

  @impl true
  def description, do: "Return upcoming follow-ups, optionally filtered by status."

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "status" => %{"type" => "string", "enum" => ["open", "done"]}
      },
      "additionalProperties" => false
    }
  end

  @impl true
  def run(args, _cwd) do
    status = Map.get(args, "status", "open")
    {:ok, JSON.encode!(%{"status" => status, "items" => []})}
  end
end
```

## 2. Add a `Helyx.Hook`

Hooks observe or gate lifecycle points (`before_tool/1`, `after_tool/1`, `before_settle/1`) and must export `limit/1` (or `limit/2`) returning a timeout in ms (`1..600_000`). A `before_tool/1` hook is fail-closed: raising or returning an invalid value denies the tool call.

Return contracts:
- `before_tool/1` → `:allow | {:allow, text} | :pass | {:deny, text}`
- `after_tool/1` → `:keep | {:replace, {:ok | :error, text}}`
- `before_settle/1` → `:settle | {:continue, text}`

Observer-only `before_tool/1` hooks should return `:pass` (not `:allow`) so they do not approve provider-owned tool calls or write audit entries.

```elixir
defmodule MyProduct.Hooks.AuditTool do
  @moduledoc false

  @behaviour Helyx.Hook

  @impl true
  def limit(_point), do: 5_000

  @impl true
  def before_tool(%{tool: "follow_ups_list"}) do
    :pass
  end

  def before_tool(_call), do: :pass
end
```

## 3. Add a `Helyx.Transport.WebSocket.Extension` (live wire ops)

Expose custom WebSocket operations to Desktop/Mobile screens and MCP (`helyx_discover` / `helyx_run`) without restarting the server. Never use reserved prefixes (`product.`, `changes.`, `mobile.`, `pair.`, `hub.`, `push.`, `records.`). Call `Helyx.Changes.touch(core, "app.<topic>")` after mutations so subscribed screens refresh immediately.

```elixir
defmodule MyProduct.Extensions.Notes do
  @behaviour Helyx.Transport.WebSocket.Extension

  @impl true
  def id, do: "notes"

  @impl true
  def ops(_opts) do
    %{
      "notes.list" => %{access: :operator, params: %{}},
      "notes.add" => %{
        access: :operator,
        params: %{"text" => {:required, :string}}
      }
    }
  end

  @impl true
  def run("notes.list", _params, _env, _opts) do
    {:ok, %{"notes" => []}}
  end

  def run("notes.add", %{"text" => text}, %{core: core}, _opts) do
    _ = Helyx.Changes.touch(core, "app.notes")
    {:ok, %{"note" => %{"text" => text}}}
  end
end
```

## 4. Register plugins, children, and wire extensions in `lib/<app>.ex`

`Helyx.ProductSupervisor` calls `plugins/0`, `children/0`, and optional `wire_extensions/0` on boot and after every `product` `reload`.

```elixir
defmodule MyProduct.Worker do
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts), do: {:ok, opts}
end

defmodule MyProduct.RegistryExample do
  def plugins do
    [
      MyProduct.Tools.FollowUps,
      MyProduct.Hooks.AuditTool
    ]
  end

  def children do
    [
      MyProduct.Worker
    ]
  end

  def wire_extensions do
    [
      MyProduct.Extensions.Notes
    ]
  end
end
```

## 5. Verify with ExUnit

Write a focused test for each new tool, hook, or wire extension (e.g. `test/<app>_test.exs`) and run `mix test` before or after reloading:

```elixir
assert {:ok, raw} = MyProduct.Tools.FollowUps.run(%{"status" => "open"}, ".")
assert {:ok, %{"status" => "open", "items" => []}} = Helyx.JSON.decode(raw)
```
