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
- `before_tool/1` → `:allow | {:allow, text} | :pass | {:deny, text} | {:suspend, ask_request} | {:suspend, ask_request, ttl_ms: ms}` (on durable answer, Core re-runs `before_tool/1` from the top passing each hook its own latest persisted answer in `input.answer`, or `nil` if unanswered)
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

## 3. Persist and query product data (`Helyx.DB.Server`, `Helyx.ProductDB`, or external DBs)

Helyx keeps Core/Hub state in `<data_dir>/helyx.db`. Store product data separately in `<data_dir>/app.db`:

- **Default (SQLite WAL):** start `{Helyx.DB.Server, data_dir: data_dir, name: MyProduct.DB, migrations: [...]}` in `children/1`. Ordered SQL strings in `:migrations` are tracked by `PRAGMA user_version`, run atomically, and snapshot existing databases before applying pending steps. To rebuild a parent table, back up and restore its `ON DELETE CASCADE` child rows; `PRAGMA foreign_keys = OFF` and `PRAGMA defer_foreign_keys = ON` do not prevent the cascade inside a migration.
- **Elixir reads/writes:** use `Helyx.DB.all/3` / `one/3` for concurrent WAL reads and `Helyx.ProductDB.transaction(core, fn conn -> ... end)` for writes (automatically touches `"app.data"` on commit).
- **Agent data tools:** `Helyx.Tool.DataQuery` (`data_query`, `{}` lists `sqlite_schema`) and `Helyx.Tool.DataWrite` (`data_write`, pre-write snapshot + `"app.data"` touch) are separate tools so `Helyx.Hook.Approval` can allow reads while gating writes. In `:safe` mode, `data_query` stays readable and `data_write` returns `:db_not_running`. Configure `plugin_config: %{product_db: [db: MyProduct.DB, data_dir: data_dir, ddl: :views_and_indexes]}` (`:ddl` is `:views_and_indexes` default, `:none`, or `:all`; pass `resolver: fn ctx -> {:ok, db_or_adapter} end` for per-session routing).
- **Schema discipline:** put tables and columns referenced by Elixir code in `:migrations`; use `data_write` for DML, views, and indexes.
- **Read-only wire queries:** add `Helyx.ProductDB.Extension` to `wire_extensions/0` to expose `"data.query"` to Desktop, Mobile, and `helyx mcp`.
- **External DBs:** scaffold with `helyx new <app> --no-db`, add the Hex client to `mix.exs`, supervise its Repo/pool in `children/1`, and optionally configure `plugin_config: %{product_db: [store: {module, target}]}`.

## 4. Add a `Helyx.Transport.WebSocket.Extension` (live wire ops)

Expose custom WebSocket ops to Desktop, Mobile, and MCP (`helyx_discover` / `helyx_run`) without restarting. Never use reserved prefixes (`product.`, `changes.`, `mobile.`, `pair.`, `hub.`, `push.`, `records.`). Call `Helyx.Changes.touch(core, "app.<topic>")` after mutations and map internal failures to `{:error, code_atom, message}`.

```elixir
defmodule MyProduct.NotesStore do
  alias Helyx.DB

  def migrations do
    [
      """
      CREATE TABLE app_notes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        text TEXT NOT NULL
      );
      """
    ]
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
       data_dir: data_dir, name: MyProduct.DB, migrations: MyProduct.NotesStore.migrations()}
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
