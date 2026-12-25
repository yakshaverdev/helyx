# Mobile Shell: React Native and Expo over Rust `core` + `net` + `ffi`

Status: accepted on 2026-12-11. Supersedes the SwiftUI-only iOS choice in `docs/adr/0015-malleable-products.md` §6 and `docs/adr/0017-desktop-shell-tauri.md` §2. The desktop shell stays Tauri v2 (ADR 0017 §1). The client-kit domain ownership in §2 (Rust `core` + `ffi` domain mirrors) is superseded by `docs/adr/0019-shared-typescript-wire-client.md`: Expo/React Native remains the mobile shell, with Rust owning transport/security over a thin tunnel and `clients/shared/wire/` owning protocol state.

## Context

ADR 0015 §6 and ADR 0017 §2 keep iOS on native SwiftUI in `clients/ios/`. That choice has three costs:

1. **Two mobile codebases.** Android needs a second app in Kotlin and Jetpack Compose, with the same screens, navigation, and state as the SwiftUI app.
2. **No fast malleable loop on the phone.** ADR 0015 makes the product malleable: the embedded agent edits the product, and the developer sees the change. A SwiftUI change needs a Mac, Xcode, a signed build, and an over-the-air install (ADR 0015 §7). One UI change takes minutes, and it stops when the Mac is offline. ADR 0015 §6 already names a React Native template as the way to get live reload without a native rebuild.
3. **The mobile UI work is mostly UI.** The hard client logic is already in Rust: WebSocket framing, transcript folding, UI block decoding, TLS certificate pinning, Ed25519 pairing, and LAN↔Tailscale failover (`clients/rust/core`, `clients/rust/net`, `clients/rust/ffi`). The mobile app needs native-feeling views over that logic, not a second copy of it.

## Decision

1. **One mobile companion app for iOS and Android in `clients/mobile/`.**
   - React Native with the New Architecture, on Expo (development builds, not Expo Go).
   - Native navigation, bottom sheets, gestures, keyboard avoidance, haptics, camera QR scanning for pairing, and SecureStore (the iOS Keychain and the Android Keystore) for the peer key.
2. **A thin local Expo native module wraps the shared Rust crate.**
   - `clients/mobile/modules/helyx-ffi/` is a local Expo module over `clients/rust/ffi`.
   - UniFFI generates the Swift bindings for iOS and the Kotlin bindings for Android from the same crate. The module adds no client logic: it passes calls and snapshots between JavaScript and the Rust connection.
   - `clients/rust/core` + `net` + `ffi` stay the single source of truth for the wire. The JavaScript layer does not frame, fold, decode, pin, sign, or fail over.
3. **The malleable mobile UI loop (ADR 0015).**
   - The embedded agent edits the mobile UI code of the product on the Helyx server.
   - The server bundles the JavaScript in seconds. This needs no Mac and no Xcode build.
   - The server pushes the signed bundle over the wire to the phone. The app checks the signature before it loads the bundle.
   - A change to native code (a new native module, a new permission, a new version of the Rust crate) still needs a native build on the Mac (ADR 0015 §7). A JavaScript bundle never changes native code.
4. **Safe Mode for a pushed bundle (ADR 0015 §8).**
   - The app embeds a bare-shell bundle: pairing, the session list, and the agent chat.
   - After 2 boots of a pushed bundle that fail before the app is healthy, the app starts the embedded bare-shell bundle, and tells the server which bundle failed.
   - A bad UI change can never lock the developer out of the agent.

## Considered options

- **Keep SwiftUI for iOS and add a Kotlin app for Android.** Rejected: two UI codebases, and each UI change still needs a native build.
- **A web view of the desktop React UI.** Rejected: no native navigation, sheets, gestures, or keyboard behavior, and no clean access to the Keychain or the camera.
- **Logic in JavaScript (a TypeScript port of the client kit).** Rejected: a second copy of the wire logic, the pinning, and the pairing crypto, with two sets of bugs.

## Consequences

- `clients/mobile/` owns its own `package.json` and Expo config. The native module builds `clients/rust/ffi` for the iOS and Android targets. `clients/rust/` stays free of mobile SDK dependencies, and its tests still run on Linux.
- `clients/ios/` was kept briefly as a reference template and retired on 2026-12-20 once `clients/mobile/` surpassed it in parity.
- Pairing uses one format on every client: the desktop shows `helyx://pair?link=<percent-encoded helyx-pair:1:...>` as a QR code (`pair.create`), and the mobile app reads it with `parse_link` of `clients/rust/ffi`.
- The server needs a bundle service for the signed JavaScript bundles and a record of the last known good bundle. This is new work, not part of this ADR.

## Retirement update (2026-12-20)

The slice-1 SwiftUI prototype in `clients/ios/` and its `.gitignore` rules have been removed. `clients/mobile/` (Expo / React Native over `clients/rust/ffi`) is the sole mobile client.
