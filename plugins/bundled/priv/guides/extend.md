# Extending a Helyx Product (Tools, Hooks, Children, and Tests)

Product-owned plugins and OTP children are declared on your product's root module (`lib/<app>.ex`) via `plugins/0` and `children/1` (or `children/0`). Keep all product modules under your product's namespace (never `Helyx.*`).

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

- **Default (zero-setup SQLite WAL):** start `{Helyx.DB.Server, data_dir: data_dir, name: MyProduct.DB, init: &MyProduct.NotesStore.init_schema/1}` in `children/1` (writes `<data_dir>/app.db`). Use `Helyx.DB.ensure_schema/5` inside `:init` to initialize once at boot (`_helyx_meta` is recorded automatically), `Helyx.DB.all/3` / `one/3` for concurrent WAL reads, and `Helyx.DB.transaction/2` for writes.
- **Schema upgrades:** match `{:error, {:version, 1}}` from `ensure_schema/5` inside `:init`, run your `ALTER TABLE` and `UPDATE _helyx_meta SET version = 2 WHERE component = 'app.notes'` inside `Helyx.DB.transaction(conn, ...)`.
- **External DBs (Postgres/Ecto, ClickHouse, Mongo, Redis, etc.):** add the Hex client to `mix.exs` and supervise its Repo/pool in `children/1`.

## 4. Add a `Helyx.Transport.WebSocket.Extension` (live wire ops)

Expose custom WebSocket operations to Desktop/Mobile screens and MCP (`helyx_discover` / `helyx_run`) without restarting the server. Never use reserved prefixes (`product.`, `changes.`, `mobile.`, `pair.`, `hub.`, `push.`, `records.`). Call `Helyx.Changes.touch(core, "app.<topic>")` after mutations so subscribed screens refresh immediately. Map internal failures to `{:error, code_atom, message}`.

```elixir
defmodule MyProduct.NotesStore do
  alias Helyx.DB

  @schema """
  CREATE TABLE app_notes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    text TEXT NOT NULL
  );
  """

  def init_schema(conn) do
    case DB.ensure_schema(conn, "app.notes", ["app_notes"], 1, @schema) do
      :ok -> :ok
      # For future schema upgrades, match `{:error, {:version, old_v}}` and migrate in `DB.transaction(conn, ...)`.
      {:error, _} = err -> err
    end
  end

  def list(db \\ MyProduct.DB, limit \\ 100) do
    with {:ok, rows} <-
           DB.all(db, "SELECT id, text FROM app_notes ORDER BY id DESC LIMIT ?1", [limit]) do
      {:ok, Enum.map(rows, fn [id, text] -> %{"id" => id, "text" => text} end)}
    end
  end

  def add(text, db \\ MyProduct.DB) do
    DB.transaction(db, fn conn ->
      with :ok <- DB.run(conn, "INSERT INTO app_notes (text) VALUES (?1)", [text]),
           {:ok, [id]} <- DB.one(conn, "SELECT last_insert_rowid()", []) do
        {:ok, %{"id" => id, "text" => text}}
      end
    end)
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
    case MyProduct.NotesStore.list() do
      {:ok, notes} -> {:ok, %{"notes" => notes}}
      {:error, _} -> {:error, :internal_error, "failed to read notes"}
    end
  end

  def run("notes.add", %{"text" => text}, %{core: core}, _opts) do
    case MyProduct.NotesStore.add(text) do
      {:ok, note} ->
        _ = Helyx.Changes.touch(core, "app.notes")
        {:ok, %{"note" => note}}

      {:error, _} ->
        {:error, :internal_error, "failed to save note"}
    end
  end
end
```

## 5. Register plugins, children, and wire extensions in `lib/<app>.ex`

`Helyx.ProductSupervisor` calls `plugins/0`, `children/1` (passing `%{data_dir: data_dir, core: core, app: app}`), and optional `wire_extensions/0` on boot and after every `product` `reload`.

```elixir
defmodule MyProduct.RegistryExample do
  def plugins do
    [
      MyProduct.Tools.FollowUps,
      MyProduct.Hooks.AuditTool
    ]
  end

  def children(%{data_dir: data_dir}) do
    [
      {Helyx.DB.Server,
       data_dir: data_dir, name: MyProduct.DB, init: &MyProduct.NotesStore.init_schema/1}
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
