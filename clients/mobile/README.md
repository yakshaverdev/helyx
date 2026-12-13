# Helyx Code mobile companion

The phone client of Helyx Code: React Native (New Architecture) and Expo SDK 58, in TypeScript. It draws The Quiet Board of `DESIGN.md` and `docs/features/helyx-ios-design.md` on iOS and Android. One local Expo native module, `modules/helyx-ffi`, wraps the UniFFI bindings of the Rust client kit (`clients/rust/ffi`). The server owns all thread state. The app draws each snapshot of one `Connection` and calls its methods.

## Layout

```text
app.config.ts              Name, scheme `helyx`, bundle ids `dev.helyx.mobile`, icons, OTA URL
assets/                    Inky app icon and transparent Android foreground for the icon and splash screen
modules/helyx-ffi/         The local Expo module
  src/index.ts             The typed JS face of the native module
  ios/HelyxFfiModule.swift Expo module over the Swift bindings; pairings in the Keychain
  android/.../HelyxFfiModule.kt  Expo module over the Kotlin bindings; pairings in EncryptedSharedPreferences
  scripts/build-rust.sh    Builds the Rust library and generates the bindings into */Generated/
src/
  App.tsx                  Fonts, store, OTA boot and safe mode, theme, deep links, stack
  lib/                     Logic with no view: types, store, bridge, mock server, attention,
                           models, transcript, diff, pairing, ota
  theme/                   The tokens of DESIGN.md and the System / Light / Dark provider
  shell/                   The product-neutral shell (no coding-agent words; a test checks it)
  products/coding_agent/   Helyx Code: project groups, Changes sheet, context strip, start fields
  __tests__/               Vitest unit tests
```

The shell knows regions, not products. `src/shell/contributions.ts` defines the regions: grouping, row facet, inspector pill and sheet, turn footer facts, context strip, New thread fields, block views, and a Settings group. `src/products/coding_agent/index.ts` fills them. With an empty registry (safe mode), the thread list shows `Working` and `Idle`, and a thread shows no pill, strip, or footer facts. `src/__tests__/shellBoundary.test.ts` fails when a shell file holds `git`, `worktree`, `branch`, `diff`, `checkout`, `commit`, `push`, or `permission`, also inside an identifier.

## Develop

Use Node 22 or later.

```sh
cd clients/mobile
npm install
npm run typecheck      # tsc --noEmit
npm test               # vitest run
npx expo start         # Expo Go, or a dev build
```

In Expo Go, on the web, or in a test, the native module is not compiled in. `src/lib/bridge.ts` then uses the mock server of `src/lib/mock.ts`. Every screen works with fixtures: open asks of each kind, a running turn, project groups, the Changes sheet, checkpoints, search, aside, handoff, and voice. To pair with the mock, paste any valid link. A prompt that contains `/fail` shows how a failed send gives back its draft.

## Build the Rust library and the bindings

`modules/helyx-ffi/scripts/build-rust.sh` builds `clients/rust/ffi` for the phone. It then runs `uniffi-bindgen` in library mode into `modules/helyx-ffi/{ios,android}/Generated/`. Git ignores these folders.

```sh
npm run build:rust -- ios       # macOS + Xcode: HelyxClientFfi.xcframework + helyx_client_ffi.swift
npm run build:rust -- android   # .so files for arm64-v8a and x86_64 + the Kotlin bindings
PROFILE=debug npm run build:rust -- android   # a faster, unoptimized build
```

Prerequisites:

- iOS: `rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios`, and Xcode.
- Android: `rustup target add aarch64-linux-android x86_64-linux-android`, `cargo install cargo-ndk`, and `ANDROID_NDK_HOME` set to an installed NDK.

The script uses `mise exec -- cargo` when mise is installed, as the rest of the repository does.

## Run on a simulator or an emulator

```sh
npm run build:rust -- ios
npx expo prebuild --platform ios
npx expo run:ios               # iOS Simulator

npm run build:rust -- android
npx expo prebuild --platform android
npx expo run:android           # Android Emulator
```

`expo prebuild` writes `ios/` and `android/`. Git ignores both: `app.config.ts` is the source. Autolinking finds the local module in `modules/` (pod `HelyxFfi`, Android module `dev.helyx.ffi.HelyxFfiModule`).

To pair, run `helyx pair --client phone` on the server. Then scan its code, paste the link, or open a `helyx://pair?link=…` URL on the phone. The app adds the fallback routes that the link carries, and the routes that you type (for example a Tailscale address after a LAN one), to `Connection.pairedWithFallbacks`. A `helyx://thread/<id>` URL opens a thread.

## OTA updates and safe mode

The JS bundle can come from the Helyx server that the phone pairs with (ADR 0015, section 8).

- OTA updates are disabled by default. To enable them, rebuild both native clients with the updated Rust bridge and set:
  - `HELYX_UPDATES_URL` to `https://<paired-host>:<port>/ota/manifest` (the device must trust the TLS certificate).
  - `HELYX_UPDATES_CODE_SIGNING_CERT` to the local file path of a PEM-formatted X.509 certificate embedded at build time for `expo-updates` native manifest verification (optional `HELYX_UPDATES_CODE_SIGNING_KEYID`, default `main`).
  - On the server, place the matching RSA private key PEM at `<data_dir>/mobile_bundles/expo_signing.pem` (or pass `expo_signing_key:` / `expo_signing_key_id:` to `Helyx.MobileBundle`) so `/ota/manifest` and rollback directives carry `expo-signature`.
- The app requests the signed manifest and reports launch health over the paired operator connection. Rust checks the Ed25519 signature and pins the server signing key on first verified manifest. Native `expo-updates` verifies the RSA manifest signature and launch-asset SHA-256 before making a downloaded update eligible for launch.
- The app requests notification permission after it connects. Push registration requires `EAS_PROJECT_ID` at build time plus platform credentials.
- `src/lib/ota.ts` counts each launch before the product runs. A launch that stays up for 30 seconds clears the count. After two launches in a row that did not get healthy, the app starts in safe mode: the bare shell with no product, and a banner with `Roll back` (back to the embedded bundle, with a clean count) and `Repair chat` (a new thread with a repair prompt).

## Limits of this slice

- The snapshot does not carry the effort or the permission mode of a session. The phone shows the values that it last set.
- The wire has no "always allow" for an approval and no conversation-only restore. The ask card and the restore menu show only what the wire can do.
- The route in use is the first route of the pairing, unless the connection line names another host.
- The fonts are Hanken Grotesk (bundled through `@expo-google-fonts`) and the mono font of the platform.
