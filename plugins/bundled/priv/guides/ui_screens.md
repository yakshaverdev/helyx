# Adding Desktop and Mobile Product Screens

Helyx ships a neutral blank-canvas bare shell for both Desktop (Tauri + React/TypeScript) and Mobile (Expo / React Native). Products contribute screens declaratively without editing the framework shells.

> **Important:** `product` `reload` only compiles and hot-reloads Elixir server code. Changes to `clients/desktop/` or `clients/mobile/` require rebuilding or running Vite/Expo against a Helyx client shell checkout (`@helyx/desktop-shell/*` and `@helyx/mobile-shell/*`).

## 1. Desktop screen (`clients/desktop/index.ts`)

Start with `workspace: "canvas"` and add `ScreenContribution` entries to `screens`. When a product contributes 2+ screens, the shell automatically renders progressive navigation while keeping Settings and recovery intact.

```tsx
import type { Product, ScreenContribution, ShellApi } from "@helyx/desktop-shell/shell/regions";

function PeopleScreen({ api }: { api: ShellApi }) {
  const connected = api.state.server.kind === "connected";
  return (
    <section className="screen-pad">
      <h1>People</h1>
      <p>Connected: {String(connected)}</p>
    </section>
  );
}

const peopleScreen: ScreenContribution = {
  id: "people",
  title: "People",
  component: PeopleScreen,
};

export const product: Product = {
  id: "fieldnotes",
  name: "Fieldnotes",
  workspace: "canvas",
  screens: [peopleScreen],
};
```

Run against the Helyx desktop shell checkout:

```bash
cd /path/to/helyx/clients/desktop
HELYX_DATA_DIR=~/.helyx/products/<app> \
  HELYX_ENTRY=/path/to/<app>/clients/desktop/main.tsx \
  npm run tauri dev
```

## 2. Mobile screen (`clients/mobile/index.ts`)

Keep the product import lazy inside `clients/mobile/App.tsx`'s `ProductLoader` so OTA safe mode stays intact if a screen throws during evaluation.

```tsx
import { Text, View } from "react-native";
import type { Product, ScreenContribution, ShellContext } from "@helyx/mobile-shell/shell/contributions";

function PeopleScreen({ ctx }: { ctx: ShellContext }) {
  return (
    <View style={{ padding: 16 }}>
      <Text>People ({ctx.state.phase})</Text>
    </View>
  );
}

const peopleScreen: ScreenContribution = {
  id: "people",
  title: "People",
  component: PeopleScreen,
};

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

## 3. Calling product ops from screens

- **Desktop:** `api.bridge.invokeOp("op_name", params)`
- **Mobile:** `ctx.store.invokeOp("op_name", params)`

Keep durable state on the Elixir server; screens should stay thin projections over server ops.
