# Zero-Node Cross-Platform Web Surface Examples

Two minimal, zero-dependency TypeScript + CSS Web Surfaces bundled by `esbuild` directly from Elixir (`Helyx.ProductSupervisor.UiBuilder`) with no `node_modules` or `package.json`:

1. **`clients/web/scene/index.ts`** — Procedural 3D WebGL wireframe scene driven by Elixir server state (`scene.get`, `scene.update`) and reactive updates (`helyx.onChange("app.scene", ...)`) when an agent tool mutates the scene.
2. **`clients/web/kanban/index.ts`** — Input-heavy interactive Kanban board verifying keyboard submission, focus preservation, scrolling columns, shell theme tokens (`helyx.theme` / `helyx.onTheme`), and allowlisted RPCs (`kanban.list`, `kanban.create`, `kanban.move`, `kanban.delete`).

Both surfaces are verified in CI via:
- `clients/desktop/src/__tests__/guides.test.ts` (strict TypeScript type-checking against `WebSurfaceBridgeWindow`)
- `plugins/bundled/test/helyx/ui_test.exs` (`UiBuilder` discovery + end-to-end WebSocket `ui.screens` / `ui.surface` / `ui.surface_invoke` + agent tool integration)
