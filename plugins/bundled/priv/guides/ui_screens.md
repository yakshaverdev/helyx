# Adding Desktop and Mobile Product Screens

Helyx ships a neutral blank-canvas bare shell for both Desktop (Tauri + React/TypeScript) and Mobile (Expo / React Native). Products contribute screens declaratively without editing the framework shells.

**Recommended default (`Helyx.UI`):** Write screens once in Elixir using `Helyx.UI` and register `Helyx.UI.Extension` in `wire_extensions/0`. Both Desktop and Mobile render declarative trees natively using pre-compiled `DESIGN.md` components—zero Node/TypeScript/Expo setup, hot-reloaded on Elixir `reload`, and 100% App Store 2.5.2 compliant. Use `Helyx.UIBlocks.html/3` for custom interactive visualizations, and opt into custom Desktop TSX or Mobile RN screens (`helyx new --custom-ui`) only when you need bespoke client components.

## 1. Declarative cross-platform screens (`Helyx.UI`, default)

Implement `@behaviour Helyx.UI.Screen` (`meta/0`, `render/2`, optional `handle_action/3`) and register `{Helyx.UI.Extension, title: ..., workspace: :canvas, screens: [...]}` in your product's `wire_extensions/0`.

- **Nodes:** `UI.screen/3`, `UI.section/3`, `UI.list/2` (`UI.list_item/3`), `UI.table/3` (`UI.column/3`, `UI.table_row/3`), `UI.chart/3` (`:bar` or `:line`), `UI.stat/3`, `UI.badge/2`, `UI.progress/2`, `UI.key_value/2`, `UI.markdown/2`, `UI.callout/3`, `UI.empty/2`, and `UI.form/4` (`UI.field/4`).
- **Actions:** `UI.action/3`, `UI.navigate/3`, `UI.sheet/3`, `UI.open_chat/2`, `UI.copy/3`, and `UI.open_url/3`.
- **Action outcomes (`handle_action/3`):** return `:ok`, `{:ok, %{"toast" => ..., "close_sheet" => true, "navigate" => %{"screen" => ..., "params" => %{}}}}`, `{:invalid, %{"field" => "reason"}}`, `{:invalid, "summary", %{"field" => "reason"}}`, `{:conflict, "reason"}`, or `{:error, "reason"}`.
- **Reactive updates:** list `"app.data"` (or custom topics touched with `Helyx.Changes.touch/2`) in `meta/0`'s `:topics`. Both `Helyx.ProductDB.transaction/3` and the agent's `data_write` tool touch `"app.data"` on commit, refreshing every connected Desktop and Mobile screen automatically.
- **Idempotency:** `ctx[:request_id]` carries an opaque per-submission string (for example `ui_...`) sent by the client when retrying a form or action. Store it durably (outside the mutable item row so retries after delete never resurrect deleted items) and reject reuse with different input via `{:conflict, ...}`.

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

Start the server with pinned TLS enabled on your LAN (or pass `--public-address <tailscale-host:port>` for remote access):

```bash
helyx dev --public
```

Then open **Desktop → Settings → Servers & Devices → Create pairing QR** and scan it with Helyx Mobile. Your `Helyx.UI` screens appear immediately on Mobile with zero Expo build step.

## 2. Custom Desktop React screens (optional — `--custom-ui`)

> **Note:** Changes to `clients/desktop/index.{tsx,ts}` (and imported files) are bundled on the server via `esbuild` and hot-reloaded in Helyx Desktop when you call `product` `reload` (or `scope: "ui"` for UI-only reloads without restarting Elixir children). Custom Desktop screens compose cleanly alongside `Helyx.UI.Extension` (custom screens win on ID collision). Put JSX screen components in `.tsx` files and import them from `index.tsx` or `index.ts`.

Start with `workspace: "canvas"` and add `ScreenContribution` entries to `screens`. When a product contributes 2+ screens, the shell automatically renders progressive navigation while keeping Settings and recovery intact.

`clients/desktop/PeopleScreen.tsx`:

```tsx
import type { ScreenContribution, ShellApi } from "@helyx/desktop-shell/shell/regions";

function PeopleScreen({ api }: { api: ShellApi }) {
  const connected = api.state.server.kind === "connected";
  return (
    <section className="screen-pad">
      <h1>People</h1>
      <p>Connected: {String(connected)}</p>
    </section>
  );
}

export const peopleScreen: ScreenContribution = {
  id: "people",
  title: "People",
  component: PeopleScreen,
};
```

`clients/desktop/index.tsx`:

```tsx
import type { Product } from "@helyx/desktop-shell/shell/regions";
import { peopleScreen } from "./PeopleScreen";

export const product: Product = {
  id: "fieldnotes",
  name: "Fieldnotes",
  workspace: "canvas",
  screens: [peopleScreen],
};
```

Run locally with zero Node.js setup via `helyx dev` inside your product directory (it boots the server, opens the prebuilt Helyx Desktop app, and hot-reloads `lib/` and `clients/desktop/` automatically on save). Type-check custom Desktop screens anytime with `tsc --noEmit -p clients/desktop/tsconfig.json` using the type definitions shipped in `helyx_plugins` (installing `@types/react` in the project root or `clients/desktop/` automatically takes precedence over the minimal fallback):

```bash
helyx dev
```

## 3. Custom Mobile React Native screens (optional — `--custom-ui`)

Changes to `clients/mobile/` require running Expo against the Helyx mobile shell (`@helyx/mobile-shell/*`). Prefer `Helyx.UI` unless you need bespoke native Mobile views. Keep the product import lazy inside `clients/mobile/App.tsx`'s `ProductLoader` so OTA safe mode stays intact if a screen throws during evaluation.

`clients/mobile/PeopleScreen.tsx`:

```tsx
import { Text, View } from "react-native";
import type { ScreenContribution, ShellContext } from "@helyx/mobile-shell/shell/contributions";

function PeopleScreen({ ctx }: { ctx: ShellContext }) {
  return (
    <View style={{ padding: 16 }}>
      <Text>People ({ctx.state.phase})</Text>
    </View>
  );
}

export const peopleScreen: ScreenContribution = {
  id: "people",
  title: "People",
  component: PeopleScreen,
};
```

`clients/mobile/index.ts`:

```ts
import type { Product } from "@helyx/mobile-shell/shell/contributions";
import { peopleScreen } from "./PeopleScreen";

export const product: Product = {
  id: "fieldnotes",
  word: "Fieldnotes",
  workspace: "canvas",
  screens: [peopleScreen],
};

export const PRODUCTS: Product[] = [product];
```

Build against the Helyx mobile shell checkout:

```bash
cd /path/to/helyx/clients/mobile
HELYX_APP_ENTRY=/path/to/<app>/clients/mobile/App.tsx npx expo export
```

## 4. Shell chrome primitives & canvas chat

Both Desktop (`api: ShellApi`) and Mobile (`ctx: ShellContext`) expose the same thin shell primitives so screens stay declarative without touching shell chrome:

- **Toasts with actions:** `api.toast("Deleted note", { label: "Undo", onClick: () => restore(id) })` (Mobile: `ctx.toast("Deleted note", { label: "Undo", onClick: () => restore(id) })`). Action callbacks run once on click and dismiss the toast.
- **Screen navigation & per-tab back stacks:** `api.openScreen("note_detail", { id: "42" })` / `ctx.openScreen("note_detail", { id: "42" })` switches tabs or opens a parameterized/detail route on the active tab's back stack. Mark detail screens `hidden: true` on `ScreenContribution` to keep them out of the sidebar/tab bar; read the active `{ screen, params }` via `api.route` / `ctx.route`, check `api.canGoBack` / `ctx.canGoBack`, and pop via `api.goBack()` / `ctx.goBack()` (Desktop renders a Titlebar Back button; Mobile renders a header Back button and wires Android's hardware Back).
- **Agent chat:** Canvas products include a toggleable agent chat panel by default (Desktop: titlebar chat icon or `⌘J`; Mobile: header chat icon). Open it programmatically with `api.openChat({ prompt: "Summarize my notes", newThread: true })` / `ctx.openChat(...)` (`prompt` only fills an empty draft so unsent user text is preserved). Set `chat: false` on `Product` to hide the canvas chat button (Safe Mode always keeps chat available for recovery).

## 5. Calling product ops and subscribing to live changes

- **Desktop & Mobile wire ops:** Both clients expose awaitable `invoke`:
  - Desktop: `const res = await api.bridge.invoke<MyResult>("op_name", params);`
  - Mobile: `const res = await ctx.store.bridge.invoke<MyResult>("op_name", params);`
  Both resolve with the parsed server reply and reject with `InvokeError` (preserving server error `code`). If your product registers `Helyx.ProductDB.Extension` in `wire_extensions/0`, screens can run read-only queries via `invoke("data.query", { sql: "SELECT * FROM ..." })`.
- **Live refresh via the shared `changes.wait` loop:** Do not start your own `changes.wait` loop per screen. Subscribe to the shell's single shared per-connection client instead:
  - Desktop: `const off = api.subscribeChanges(["app.people"], () => refetch());`
  - Mobile: `const off = ctx.store.subscribeChanges(["app.people"], () => refetch());`
  Whenever server code calls `Helyx.Changes.touch(core, "app.people")` or `Helyx.ProductDB` commits (`"app.data"`), matching subscribers are notified (including topic advances that occurred while offline). Subscribers that join while disconnected (or whose initial snapshot was interrupted) receive a catch-up notification (`event.bootChanged: true`) once the connection opens, and server restarts deliver `event.bootChanged: true` to all subscribers; brief drops where both `boot` and `revs` are unchanged stay silent for already-synced subscribers.
- Note: `welcome.extensions` (available on Desktop `api.state.server.extensions` and Mobile `ctx.state.snapshot.extensions`) lists extension IDs present at handshake time; wire ops added by a later `reload` are immediately callable on open connections without reconnecting.

Keep durable state on the Elixir server; screens should stay thin projections over server ops.
