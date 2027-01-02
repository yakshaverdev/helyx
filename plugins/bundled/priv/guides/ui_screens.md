# Adding Desktop and Mobile Product Screens

Desktop (Tauri + React/TypeScript) and Mobile (Expo / React Native) render product screens without modifying the framework shells.

- **Tier 1 (`Helyx.UI`, default):** Write screens once in Elixir with `Helyx.UI` and register `Helyx.UI.Extension` in `wire_extensions/0`. Both Desktop and Mobile render them natively and hot-reload on Elixir `reload`. The built-in catalog is intentionally frozen; apps that ship a custom native shell can register app-specific components via `Helyx.UI.widget/3`.
- **Tier 2 (Cross-Platform Web Surfaces):** For rich interactive UIs (canvas, WebGL, games, Kanban boards, custom editors), declare a screen with `renderer: :web` and an explicit `ops` allowlist, and put its TypeScript/JavaScript source under `clients/web/<name>/index.ts`. Zero-Node `esbuild` compiles it into a self-contained browser ESM bundle that runs inside isolated WebViews on Desktop and Mobile via the allowlisted `window.helyx` bridge — hot-reloaded on save with zero Node or Expo build.
- **Inline chat visuals:** Return display-only blocks via `Helyx.UI.to_ui_block/2`, or permanently unprivileged sandboxed HTML via `Helyx.UIBlocks.html/3`.

## 1. Declarative cross-platform screens (`Helyx.UI`, default)

Implement `@behaviour Helyx.UI.Screen` (`meta/0`, `render/2`, optional `handle_action/3`) and register `{Helyx.UI.Extension, title: ..., workspace: :canvas, screens: [...]}` in `wire_extensions/0`.

- **Nodes (frozen built-in catalog):** `UI.screen/3`, `UI.section/3`, `UI.list/2` (`UI.list_item/3`), `UI.table/3` (`UI.column/3`, `UI.table_row/3`), `UI.chart/3` (`:bar` or `:line`), `UI.stat/3`, `UI.badge/2`, `UI.progress/2`, `UI.key_value/2`, `UI.markdown/2`, `UI.callout/3`, `UI.empty/2`, `UI.form/4` (`UI.field/4`), and the app-layer escape hatch `UI.widget/3` (renders a custom widget if registered in your shell, or its declarative `fallback` node otherwise).
- **Actions:** `UI.action/3`, `UI.navigate/3`, `UI.sheet/3`, `UI.open_chat/2`, `UI.copy/3`, and `UI.open_url/3`.
- **Action outcomes (`handle_action/3`):** return `:ok`, `{:ok, %{"toast" => ..., "close_sheet" => true, "navigate" => %{"screen" => ..., "params" => %{}}}}`, `{:invalid, %{"field" => "reason"}}`, `{:invalid, "summary", %{"field" => "reason"}}`, `{:conflict, "reason"}`, or `{:error, "reason"}`.
- **Reactive updates:** list `"app.data"` (or custom topics touched with `Helyx.Changes.touch/2`) in `meta/0`'s `:topics`. Both `Helyx.ProductDB.transaction/3` and `data_write` touch `"app.data"` on commit.
- **Idempotency:** `ctx[:request_id]` carries a per-submission string on client retries. Store it durably (outside mutable rows so retries after delete never recreate rows) and return `{:conflict, ...}` on reuse with different input.

`lib/my_product/screens/items.ex`:

```elixir
defmodule MyProduct.Screens.Items do
  @behaviour Helyx.UI.Screen

  alias Helyx.{DB, ProductDB, UI}

  @impl true
  def meta do
    %{
      id: "items",
      title: "Items",
      icon: "list",
      topics: ["app.data"],
      default: true
    }
  end

  @impl true
  def render(_params, ctx) do
    add_form =
      UI.form(
        "new_item",
        "create",
        [
          UI.field("title", "text", "Title", required: true, placeholder: "Follow up with Alex")
        ],
        title: "New Item",
        submit_label: "Save"
      )

    body =
      case ProductDB.query(
             ctx.core,
             "SELECT id, substr(title, 1, 200) FROM items WHERE id > 0 ORDER BY id DESC LIMIT 50"
           ) do
        {:ok, %{rows: rows}} ->
          items =
            Enum.map(rows, fn [id, title] ->
              id_str = Integer.to_string(id)

              UI.list_item(id_str, title,
                actions: [UI.action("delete", "Delete", params: %{"id" => id_str}, tone: "danger")]
              )
            end)

          [
            UI.stat("Count", length(items)),
            UI.list(
              items,
              searchable: true,
              empty_title: "No items yet",
              empty_body: "Create an item or ask the assistant to add one."
            )
          ]

        {:error, reason} ->
          [UI.callout("Database unavailable", "Could not query items (#{inspect(reason)})", tone: "warning")]
      end

    UI.screen(
      "Items",
      body,
      subtitle: "Cross-platform declarative screen",
      actions: [
        UI.sheet("add_item", "Add Item", add_form, icon: "plus", tone: "info"),
        UI.open_chat("Ask Agent", prompt: "Summarize my items", icon: "chat")
      ]
    )
  end

  @impl true
  def handle_action("create", params, ctx) do
    case Map.get(params, "title") do
      raw when is_binary(raw) ->
        if not String.valid?(raw) or String.contains?(raw, <<0>>) do
          {:invalid, %{"title" => "Title must be valid text without NUL bytes"}}
        else
          case String.trim(raw) do
            "" ->
              {:invalid, %{"title" => "Title is required"}}

            title ->
              request_id =
                case ctx[:request_id] do
                  id when is_binary(id) and id != "" -> id
                  _ -> nil
                end

              case ProductDB.transaction(ctx.core, &insert_item(&1, title, request_id)) do
                :ok -> {:ok, %{"toast" => "Added item", "close_sheet" => true}}
                {:error, :request_id_conflict} -> {:conflict, "request_id already used with different input"}
                {:error, reason} -> {:error, "save failed: #{inspect(reason)}"}
              end
          end
        end

      _ ->
        {:invalid, %{"title" => "Title must be text"}}
    end
  end

  def handle_action("delete", %{"id" => raw_id}, ctx) when is_binary(raw_id) do
    case Integer.parse(raw_id) do
      {id, ""} when id > 0 ->
        case ProductDB.transaction(ctx.core, fn conn ->
               DB.run(conn, "DELETE FROM items WHERE id = ?1", [id])
             end) do
          :ok -> {:ok, %{"toast" => "Deleted item"}}
          {:error, reason} -> {:error, "delete failed: #{inspect(reason)}"}
        end

      _ ->
        {:error, "invalid item id"}
    end
  end

  def handle_action(other, _params, _ctx), do: {:error, "unknown action #{inspect(other)}"}

  defp insert_item(conn, title, nil) do
    DB.run(conn, "INSERT INTO items (title) VALUES (?1)", [title])
  end

  defp insert_item(conn, title, request_id) do
    payload_hash = :crypto.hash(:sha256, title) |> Base.encode16(case: :lower)

    case DB.one(conn, "SELECT payload_hash FROM item_requests WHERE request_id = ?1", [request_id]) do
      {:ok, [^payload_hash]} ->
        :ok

      {:ok, [_other]} ->
        {:error, :request_id_conflict}

      {:ok, nil} ->
        with :ok <-
               DB.run(
                 conn,
                 "INSERT INTO item_requests (request_id, payload_hash) VALUES (?1, ?2)",
                 [request_id, payload_hash]
               ) do
          DB.run(conn, "INSERT INTO items (title) VALUES (?1)", [title])
        end

      {:error, _} = err ->
        err
    end
  end
end
```

Register the database migration and `Helyx.UI.Extension` in your product module (`children/1` and `wire_extensions/0`):

```elixir
defmodule MyProduct.UIExtensionExample do
  def children(%{data_dir: data_dir}) do
    [
      {Helyx.DB.Server, data_dir: data_dir, name: MyProduct.DB, migrations: migrations()}
    ]
  end

  def migrations do
    [
      """
      CREATE TABLE IF NOT EXISTS items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS item_requests (
        request_id TEXT PRIMARY KEY,
        payload_hash TEXT NOT NULL
      );
      """
    ]
  end

  def wire_extensions do
    [
      {Helyx.UI.Extension,
       title: "My Product",
       workspace: :canvas,
       screens: [MyProduct.Screens.Items]}
    ]
  end
end
```

### Inline display-only chat blocks (`Helyx.UI.to_ui_block/2`)

Tools can return validated display-only `Helyx.UI` blocks (`stat`, `table`, `chart`, `badge`, `progress`, `key_value`, `markdown`, `callout`, `section`, `empty`) inside chat transcripts without modifying `Helyx.Core`:

```elixir
{:ok, block} =
  Helyx.UI.to_ui_block(
    Helyx.UI.chart(:bar, [%{label: "Mon", value: 4}, %{label: "Tue", value: 7}],
      title: "Completed"
    ),
    "Completed: Mon 4, Tue 7"
  )

assert block["kind"] == "ui"
```

### Pairing Mobile and remote devices

Start the server with TLS on your LAN (or pass `--public-address <host:port>` for remote access):

```bash
helyx dev --public
```

Open **Desktop → Settings → Servers & Devices → Create pairing QR** and scan it with Helyx Mobile.

## 2. Cross-Platform Web Surfaces (`renderer: :web`)

When a screen needs rich interactivity beyond `Helyx.UI` (canvas, WebGL, drag-and-drop boards, custom editors, games), declare a screen with `renderer: :web` in your `Helyx.UI.Extension` `screens:` list and place its source under `clients/web/<screen_id>/index.{ts,tsx,js,jsx}` (or `clients/web/index.ts` for a single default surface).

- **Zero Node / zero Expo rebuild:** `esbuild` bundles `clients/web/` into self-contained browser ESM (`js` + `css`, up to 4 MiB per surface) on `product` `reload` (`scope: "ui"` skips Elixir restarts). Both Desktop (`<iframe sandbox="allow-scripts">` with no `allow-same-origin`) and paired Mobile (`react-native-webview` with navigation locked and `frame-src 'none'` CSP) hot-reload the surface immediately.
- **Explicit allowlist (`ops` + `topics`):** Every Web Surface declares the exact product `wire_extensions` ops it may call (`ops: ["board.state", "board.move"]`) and change topics it may observe (`topics: ["app.board"]`). Both the client bridge and the server (`ui.surface_invoke`) enforce `connection Authority ∩ declared screen ops ∩ product policy` and reject all core/control ops (`prompt`, `answer`, `set_mode`, `product.*`, `pair.*`, `ui.*`, etc.).
- **Safe-mode & hang recovery:** On Desktop, **Helyx → Reload Without Product** writes a one-shot safe-boot marker in Rust and restarts the Desktop process into safe mode without depending on page JS, recovering even if surface JS hangs the WebView. Repeated surface crashes automatically trip a per-surface recovery fallback.

Declare the screen in Elixir (`lib/my_product/screens/board.ex`):

```elixir
defmodule MyProduct.Screens.Board do
  @behaviour Helyx.UI.Screen

  @impl true
  def meta do
    %{
      id: "board",
      title: "Board",
      icon: "list",
      renderer: :web,
      entry: "clients/web/board/index.ts",
      ops: ["board.state", "board.move"],
      topics: ["app.board"],
      chrome: :default
    }
  end
end
```

Write the browser bundle (`clients/web/board/index.ts`):

```ts
// `window.helyx` is injected and frozen by the Desktop and Mobile hosts before the bundle runs.
const helyx = window.helyx;

interface BoardCard {
  id: string;
  title: string;
  column: string;
}

interface BoardState {
  cards: BoardCard[];
}

async function render(): Promise<void> {
  const root = document.getElementById("root");
  if (!root) return;

  const { cards } = await helyx.invoke<BoardState>("board.state");
  root.innerHTML = "";
  for (const card of cards) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.textContent = `${card.title} (${card.column})`;
    btn.onclick = async () => {
      await helyx.invoke("board.move", { id: card.id, column: "done" });
      helyx.toast(`Moved "${card.title}"`);
    };
    root.appendChild(btn);
  }
}

helyx.onChange("app.board", () => {
  void render();
});
helyx.onTheme((theme) => {
  document.documentElement.dataset.theme = theme.scheme;
});

void render();
```

Run locally via `helyx dev` — edits to `clients/web/` automatically trigger a UI-only hot reload on Desktop and paired Mobile devices:

```bash
helyx dev
```

## 3. `window.helyx` bridge API

Every Web Surface runs inside an isolated WebView with a frozen `window.helyx` object:

- `helyx.invoke<T>(op, params?)` — calls an allowlisted product wire op through `ui.surface_invoke` (max 4 in-flight calls per connection enforced client-side and server-side, 30 s client timeout, params bounded to 512 KiB JSON, 2,048 keys/list items, depth 16). Rejects with `{ code, message }` if the op is not declared in `meta/0`, fails server authorization, or the host disconnects/reloads; surfaces should retry transient `"busy"` responses.
- `helyx.onChange(topic, handler)` — subscribes to an allowlisted `Helyx.Changes` topic from `meta/0` and returns an unsubscribe function.
- `helyx.theme` / `helyx.onTheme(handler)` — current shell theme `scheme` (`"light"` | `"dark"`), semantic color `tokens`, and mobile `safeArea` insets (also exposed as `--<token>` and `--safe-*` CSS custom properties). Updates live without reloading the surface.
- `helyx.openChat({ prompt?, newThread? })` — opens the shell's agent chat panel with a draft prompt (never auto-submits).
- `helyx.toast(message)` — displays a short shell toast notification.

## 4. App-layer custom widgets (`Helyx.UI.widget/3`)

Products that compile their own Desktop or Mobile shell can extend `Helyx.UI` without modifying framework code by passing a `widgets` map to `DeclarativeScreen` and emitting `UI.widget("my_widget", %{...}, fallback: UI.callout(...))` from Elixir. Any shell that does not register `"my_widget"` (including the bare prebuilt shell) automatically renders the declarative `fallback` node.

Keep durable state on the Elixir server; screens and Web Surfaces stay thin projections over server ops.
