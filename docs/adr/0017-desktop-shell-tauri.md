# Desktop Shell: Tauri v2 over Rust `core` + `net`

Status: accepted on 2026-12-09. Supersedes the GPUI desktop shell choice in `docs/adr/0006-client-contract.md` and `docs/adr/0016-simplification-reset.md` §4 for desktop; SwiftUI remains the native iOS client. §2 is superseded by `docs/adr/0018-mobile-shell-expo-rn.md`: the mobile client moves to Expo/React Native in `clients/mobile/`. The client-kit domain ownership in §1 (Rust `core` owning protocol state/folding) is superseded by `docs/adr/0019-shared-typescript-wire-client.md`: Tauri remains the desktop shell, with Rust owning transport/security and `clients/shared/wire/` owning protocol state.

## Context

`clients/rust/app` used `gpui 0.2.2` for the macOS desktop client (`helyx-desktop`). In practice, `gpui 0.2.2` is a low-level GPU canvas without a built-in widget kit (no multiline text editor, popovers/dropdowns, native text selection, markdown/syntax-diff renderer, Mermaid renderer, or terminal widget), and running a bare binary outside a `.app` bundle failed to integrate with the macOS menu bar cleanly.

Building a daily-driver coding control plane (**Helyx Code**, `docs/features/helyx-code-ux-scope.md`) on top of raw GPUI `div()`s adds massive accidental UI complexity, whereas all state, sessions, Hub storage, providers, worktrees, checkpoints, and wire transport already live cleanly in Elixir (`Helyx.Core` / `Helyx.Hub`) and Rust (`clients/rust/core` + `clients/rust/net`).

## Decision

1. **Desktop shell moves to Tauri v2 (`clients/desktop/`).**
   - `clients/desktop/src-tauri/` hosts `helyx-client-core` and `helyx-client-net` directly in-process in Rust (no extra FFI boundary, preserving TLS certificate pinning, Ed25519 pairing, and LAN↔Tailscale failover).
   - Native macOS menu bar (all 8 menus from `docs/features/helyx-code-ux-scope.md`), `.app` bundle, and `.dmg` packaging use Tauri v2's native macOS integration and system WKWebView (~10 MB binary, cross-platform macOS/Linux/Windows).
   - `clients/desktop/src/` is a thin React + TypeScript UI over the Rust bridge, preserving the 4 bare-shell extension slots (`docs/features/coding-agent-roadmap.md`).
2. **iOS stays native SwiftUI (`clients/ios/`).**
   - `clients/ios` continues to share `clients/rust/core` + `net` + `ffi`.
3. **Retire `clients/rust/app` once `clients/desktop` reaches v1 parity.**
   - `clients/rust/core`, `net`, and `ffi` remain in `clients/rust/` untouched and tested on Linux via `cargo test --locked --workspace`.

## Consequences

- `clients/desktop/` owns its own `package.json` (Vite + React + TypeScript) and `src-tauri/Cargo.toml` (path deps on `../../rust/core` and `../../rust/net`), keeping `clients/rust/` free of GTK/WebKit system dependencies on headless Linux CI.
- `apps/coding_agent/lib/coding_agent/app_launcher.ex` (`helyx --app code` / `helyx code`) looks for the Tauri desktop app binary (`Helyx Code.app` / `helyx-code`).

## Retirement update (2026-12-20)

`clients/rust/app` (crate `helyx-desktop`), its `clients/rust/macos-only` precommit exception, and the `helyx-desktop` fallback discovery in `apps/coding_agent/lib/coding_agent/app_launcher.ex` have been removed. `clients/rust` now contains only `core`, `net`, and `ffi`, and `CodingAgent.AppLauncher` resolves `helyx-code` / `Helyx Code.app` exclusively.
