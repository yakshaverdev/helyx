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

## 3. Persist product data (`Helyx.DB.Server` or any external DB)

Helyx keeps Core/Hub state in `<data_dir>/helyx.db`. Store your product's own data separately so app migrations never interfere with Core or `:safe` mode:

- **Default (zero-setup SQLite WAL):** start `{Helyx.DB.Server, data_dir: data_dir, name: MyProduct.DB}` in `children/0` (writes `<data_dir>/app.db`) and use `Helyx.DB.ensure_schema/5`, `transaction/2`, `read/2`, `run/3`, `all/3`, `one/3`. `ensure_schema/5` records `_helyx_meta` automatically.
- **External DBs (Postgres/Ecto, ClickHouse, Mongo, Redis, etc.):** add the Hex client to `mix.exs` and supervise its Repo/pool in `children/0`.

## 4. Add a `Helyx.Transport.WebSocket.Extension` (live wire ops)

Expose custom WebSocket operations to Desktop/Mobile screens and MCP (`helyx_discover` / `helyx_run`) without restarting the server. Never use reserved prefixes (`product.`, `changes.`, `mobile.`, `pair.`, `hub.`, `push.`, `records.`). Call `Helyx.Changes.touch(core, "app.<topic>")` after mutations so subscribed screens refresh immediately.

```elixir
defmodule MyProduct.NotesStore do
  alias Helyx.DB

  @schema """
  CREATE TABLE app_notes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    text TEXT NOT NULL
  );
  """

  def ensure_schema(db \\ MyProduct.DB) do
    DB.ensure_schema(db, "app.notes", ["app_notes"], 1, @schema)
  end

  def list(db \\ MyProduct.DB) do
    with :ok <- ensure_schema(db),
         {:ok, rows} <- DB.all(db, "SELECT id, text FROM app_notes ORDER BY id DESC", []) do
      {:ok, Enum.map(rows, fn [id, text] -> %{"id" => id, "text" => text} end)}
    end
  end

  def add(text, db \\ MyProduct.DB) do
    with :ok <- ensure_schema(db) do
      DB.transaction(db, fn conn ->
        with :ok <- DB.run(conn, "INSERT INTO app_notes (text) VALUES (?1)", [text]),
             {:ok, [id]} <- DB.one(conn, "SELECT last_insert_rowid()", []) do
          {:ok, %{"id" => id, "text" => text}}
        end
      end)
    end
  end
end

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
    with {:ok, notes} <- MyProduct.NotesStore.list() do
      {:ok, %{"notes" => notes}}
    end
  end

  def run("notes.add", %{"text" => text}, %{core: core}, _opts) do
    with {:ok, note} <- MyProduct.NotesStore.add(text) do
      _ = Helyx.Changes.touch(core, "app.notes")
      {:ok, %{"note" => note}}
    end
  end
end
```

## 5. Register plugins, children, and wire extensions in `lib/<app>.ex`

`Helyx.ProductSupervisor` calls `plugins/0`, `children/0`, and optional `wire_extensions/0` on boot and after every `product` `reload`.

```elixir
defmodule MyProduct.RegistryExample do
  def plugins do
    [
      MyProduct.Tools.FollowUps,
      MyProduct.Hooks.AuditTool
    ]
  end

  def children do
    data_dir = Application.get_env(:my_product, :data_dir, "~/.helyx/products/my_product")

    [
      {Helyx.DB.Server, data_dir: Path.expand(data_dir), name: MyProduct.DB}
    ]
  end

  def wire_extensions do
    [
      MyProduct.Extensions.Notes
    ]
  end
end
```

## 6. Verify with ExUnit

Write a focused test for each new tool, hook, or wire extension (e.g. `test/<app>_test.exs`) and run `mix test` before or after reloading:

```elixir
assert {:ok, raw} = MyProduct.Tools.FollowUps.run(%{"status" => "open"}, ".")
assert {:ok, %{"status" => "open", "items" => []}} = Helyx.JSON.decode(raw)
```
