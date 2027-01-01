# Adding Desktop and Mobile Product Screens

Helyx ships a neutral blank-canvas bare shell for both Desktop (Tauri + React/TypeScript) and Mobile (Expo / React Native). Products contribute screens declaratively without editing the framework shells.

> **Important:** Changes to `clients/desktop/index.{tsx,ts}` (and imported files) are bundled on the server via `esbuild` and hot-reloaded in Helyx Desktop when you call `product` `reload` (or `scope: "ui"` for UI-only reloads without restarting Elixir children). Changes to `clients/mobile/` still require running Expo against the Helyx mobile shell (`@helyx/mobile-shell/*`). Put JSX screen components in `.tsx` files and import them from `index.tsx` or `index.ts`.

## 1. Desktop screen (`clients/desktop/PeopleScreen.tsx` + `index.tsx`)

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

Run locally with zero Node.js setup via `helyx dev` inside your product directory (it boots the server, opens the prebuilt Helyx Desktop app, and hot-reloads `clients/desktop/` automatically on save). Type-check Desktop screens anytime with `tsc --noEmit -p clients/desktop/tsconfig.json` using the type definitions shipped in `helyx_plugins` (installing `@types/react` in the project root or `clients/desktop/` automatically takes precedence over the minimal fallback):

```bash
helyx dev
```

## 2. Mobile screen (`clients/mobile/PeopleScreen.tsx` + `index.ts`)

Keep the product import lazy inside `clients/mobile/App.tsx`'s `ProductLoader` so OTA safe mode stays intact if a screen throws during evaluation.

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

## 3. Shell chrome primitives & canvas chat

Both Desktop (`api: ShellApi`) and Mobile (`ctx: ShellContext`) expose the same thin shell primitives so screens stay declarative without touching shell chrome:

- **Toasts with actions:** `api.toast("Deleted note", { label: "Undo", onClick: () => restore(id) })` (Mobile: `ctx.toast("Deleted note", { label: "Undo", onClick: () => restore(id) })`). Action callbacks run once on click and dismiss the toast.
- **Screen navigation & per-tab back stacks:** `api.openScreen("note_detail", { id: "42" })` / `ctx.openScreen("note_detail", { id: "42" })` switches tabs or opens a parameterized/detail route on the active tab's back stack. Mark detail screens `hidden: true` on `ScreenContribution` to keep them out of the sidebar/tab bar; read the active `{ screen, params }` via `api.route` / `ctx.route`, check `api.canGoBack` / `ctx.canGoBack`, and pop via `api.goBack()` / `ctx.goBack()` (Desktop renders a Titlebar Back button; Mobile renders a header Back button and wires Android's hardware Back).
- **Agent chat:** Canvas products include a toggleable agent chat panel by default (Desktop: titlebar chat icon or `⌘J`; Mobile: header chat icon). Open it programmatically with `api.openChat({ prompt: "Summarize my notes", newThread: true })` / `ctx.openChat(...)` (`prompt` only fills an empty draft so unsent user text is preserved). Set `chat: false` on `Product` to hide the canvas chat button (Safe Mode always keeps chat available for recovery).

## 4. Calling product ops and subscribing to live changes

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
