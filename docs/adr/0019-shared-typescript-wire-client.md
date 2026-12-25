# Shared TypeScript Wire Client over Thin Rust Transport Tunnel

Status: accepted on 2026-12-25. Supersedes the client-kit domain ownership decisions in `docs/adr/0017-desktop-shell-tauri.md` §1 and `docs/adr/0018-mobile-shell-expo-rn.md` §2. Desktop remains Tauri v2 (`clients/desktop/`) and mobile remains Expo/React Native (`clients/mobile/`).

## Context

ADR 0017 and ADR 0018 placed the entire client domain layer — WebSocket framing, handshake, 36 typed wire operations, session transcript folding, live records folding, UI block decoding, and usage accumulation — inside `clients/rust/core` + `clients/rust/net` + `clients/rust/ffi`.

Both native clients are now TypeScript UIs (Tauri React on desktop, Expo/React Native on mobile), and the former SwiftUI and GPUI clients have been retired. Keeping wire domain state and typed views in Rust imposes heavy accidental complexity across two FFI boundaries:

1. **Double translation on Desktop:** `clients/desktop/src-tauri/` maintains `ops.rs` and `*View` mirror structs in `state.rs` to re-encode `helyx-client-core` structs to JSON, which `clients/desktop/src/lib/bridge.ts` then maps again into TypeScript view models.
2. **Triple translation on Mobile:** `clients/rust/ffi` maintains `types.rs`, `convert.rs`, and `blocks.rs` for UniFFI, and `clients/mobile/modules/helyx-ffi/` uses Swift/Kotlin reflection to mirror every struct and enum into JavaScript.
3. **Duplicated mocks and drift:** UI tests and preview/mock modes in Desktop and Mobile cannot reuse the Rust domain state without duplicating ~1,000+ lines of mock wire behavior in TypeScript, which has already caused schema drift (e.g., diff UI block hunk decoding).

At the same time, the transport and security boundary genuinely belongs in native Rust: TLS 1.3 with SPKI certificate pinning, Ed25519 peer identity signing, HMAC-SHA256 token/pairing challenge proofs, LAN↔Tailscale route failover, OS keychain/credential storage, and background socket reconnect/watchdog cannot be safely or portably implemented in WebView/RN JavaScript.

## Decision

1. **Split client ownership at the authenticated WebSocket text-frame boundary.**
   - **Native Rust owns transport and security (`clients/rust/net` + thin Tauri/UniFFI shell bridges):**
     - TLS 1.3, SPKI certificate pinning, Ed25519 peer keys, token/pairing HMAC-SHA256 handshake (`challenge` → `hello` → `welcome`/`refused`), WebSocket framing, route failover, reconnect backoff, heartbeat/watchdog, bounded frame batching, and local server/credential lifecycle.
     - Long-lived credentials (local server tokens and Ed25519 peer private keys) never cross into JavaScript. As an explicit display exception, a one-time pairing link returned by `pair.create` (which embeds its short-lived bootstrap token, `docs/features/pairing.md`) crosses to Desktop UI solely for QR/copy display; Mobile passes scanned pairing links directly to the native tunnel without storing the bootstrap token in JavaScript.
   - **Shared TypeScript owns protocol logic and reactive state (`clients/shared/wire/`):**
     - Post-welcome wire frame validation against protocol 1 bounds (`test/fixtures/wire/bounds.json`).
     - Operation encoding, request tracking, per-operation deadlines, and ADR 0006 §4 unknown-on-disconnect semantics.
     - Session subscription reconciliation (`subscribe`/`unsubscribe` with `after` replay, `answers: true`, ack cadence of 1,024, 16-subscription cap, hold/refusal tracking).
     - Session transcript folding, tool call/result pairing, live records feed folding, usage/context estimation, and UI block decoding (`clients/shared/diff.ts`, etc.).
     - Pure TypeScript with zero external package dependencies so both Vite (Desktop) and Metro (Mobile) import it directly.
2. **Single ordered tunnel event callback with a monotonic connection `epoch`.**
   - The native tunnel delivers both status transitions (`starting`, `connected`, `reconnecting`, `refused`, `closed`, `error`) and inbound post-welcome frame batches through **one** ordered event stream (`TunnelEvent`), tagged with a monotonically increasing connection `epoch`.
   - Separate `on_status` and `on_frames` callbacks are forbidden: async Tauri `Channel` and Expo native event bridges can reorder independent channels, causing stale frames from a closed socket to corrupt a new connection or arrive before `connected`.
   - JavaScript ignores any event from a stale `epoch` and passes `epoch` back on `send(epoch, frames)` and `breakConnection(epoch, reason)`.
   - **Attach replay rule:** `Tunnel.onEvent` MUST synchronously (or before any frame of the current epoch) deliver the current connection status for the active `epoch` when a listener attaches, so a client attaching to an already-connected tunnel never observes frames before `connected`.
   - **Single client per epoch:** Each connection `epoch` is owned by at most one `WireClient`. A replacement client attaching to a previously used tunnel ignores the claimed epoch and waits for a fresh connection `epoch`, preventing request-ID collisions with in-flight server requests from the disposed client. `Tunnel.send` must not throw synchronously; write failures are reported as status events.
3. **Conformance parity before deletion.**
   - `clients/shared/wire/` runs the client wire conformance fixtures (`test/fixtures/wire/bounds.json`, `server_frames.json`, `folds.json`, and `records.json`; `client_frames.json` is the server suite) in Vitest before any legacy Rust domain modules are removed.
   - Note: because JavaScript uses standard `JSON.parse`, numeric fields accept JSON float-syntax integers such as `1.0` or `1e2` that protocol 1 servers never emit; wire bounds, non-negative integer constraints, and safe sequence numbers are still enforced.
   - Rust `clients/rust/net` retains handshake and live transport tests (including `live.rs` for Elixir's `mix test --include cargo` job).

## Consequences

- Desktop (`clients/desktop`) and Mobile (`clients/mobile`) share one protocol implementation and one fake `Tunnel` for tests, eliminating `src-tauri/src/ops.rs`, `*View` mirrors, `ffi` domain mirror types/converters, and Swift/Kotlin reflection wrappers.
- A future non-JS native client (if ever built) can still build on the Rust transport tunnel and the language-neutral `test/fixtures/wire/` conformance fixtures.
- The server wire protocol (protocol 1) and all security guarantees (TLS 1.3, SPKI pinning, Ed25519 pairing, bounded frames, no secrets in JS) are unchanged.
