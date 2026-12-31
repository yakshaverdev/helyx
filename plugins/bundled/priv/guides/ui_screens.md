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
- **Screen navigation:** `api.openScreen("people")` / `ctx.openScreen("people")` switches to another contributed screen by `id`.
- **Agent chat:** Canvas products include a toggleable agent chat panel by default (Desktop: titlebar chat icon or `⌘J`; Mobile: header chat icon). Open it programmatically with `api.openChat({ prompt: "Summarize my notes", newThread: true })` / `ctx.openChat(...)` (`prompt` only fills an empty draft so unsent user text is preserved). Set `chat: false` on `Product` to hide the canvas chat button (Safe Mode always keeps chat available for recovery).

## 4. Calling product ops and subscribing to live changes

- **Desktop:** `const res = await api.bridge.invoke<MyResult>("op_name", params);` (resolves with the parsed server reply; rejects with `InvokeError`). If your product registers the opt-in `Helyx.ProductDB.Extension` in `wire_extensions/0`, screens can also run read-only queries via `api.bridge.invoke("data.query", { sql: "SELECT * FROM ..." })`.
- **Mobile:** `const send = await ctx.store.bridge.invokeOp("op_name", JSON.stringify(params));` (returns a send ID; read replies via `ctx.store.onReplies(...)` or `ctx.state.snapshot.replies`).
- **Live refresh without polling:** Call `changes.wait` (`{ after?: { boot, revs }, wait_ms?: 25000 }`) in a loop, always echoing the full `revs` map returned by the previous response (sending only a subset causes immediate returns). Whenever server code calls `Helyx.Changes.touch(core, "app.people")`, `Helyx.ProductDB` commits (`"app.data"`), or `ProductSupervisor` bumps `"helyx.product"`, `changes.wait` resolves with `{ boot, revs, changed: true }`; re-fetch only the screens whose topic revision advanced (or all screens if `boot` changed).
- Note: `welcome.extensions` lists extension IDs present at handshake time; wire ops added by a later `reload` are immediately callable on open connections without reconnecting.

Keep durable state on the Elixir server; screens should stay thin projections over server ops.
