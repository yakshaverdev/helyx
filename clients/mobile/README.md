# Helyx mobile companion

The phone client of Helyx: React Native (New Architecture) and Expo SDK 58, in TypeScript. It uses the tokens in `DESIGN.md` on iOS and Android. One local Expo native module, `modules/helyx-ffi`, wraps the thin UniFFI transport `Tunnel` in `clients/rust/ffi`, while `clients/shared/wire/` (`WireClient`) owns protocol state and operations. The server owns all thread state.

## Layout

```text
app.config.ts              Name, scheme `helyx`, bundle ids `dev.helyx.mobile`, icons
assets/                    Inky app icon and transparent Android foreground for the icon and splash screen
modules/helyx-ffi/         The local Expo module
  src/index.ts             The typed JS face of the native module
  ios/HelyxFfiModule.swift Expo module over the Swift bindings; pairings in the Keychain
  android/.../HelyxFfiModule.kt  Expo module over the Kotlin bindings; pairings in EncryptedSharedPreferences
  scripts/build-rust.sh    Builds the Rust library and generates the bindings into */Generated/
src/
  App.tsx                  Fonts, store, theme, deep links, stack
  lib/                     Logic with no view: types, store, wire bridge, attention,
                           models, transcript, diff, pairing
  theme/                   The tokens of DESIGN.md and the System / Light / Dark provider
  shell/                   The product-neutral shell (no coding-agent words; a test checks it)
  __tests__/               Vitest unit tests
```

The shell knows regions, not products. `src/shell/contributions.ts` defines the regions: grouping, row facet, inspector pill and sheet, turn footer facts, context strip, New thread fields, block views, and a Settings group. Products (such as `apps/coding_agent/clients/mobile/index.ts`) fill them. With an empty registry (safe mode), the thread list shows `Working` and `Idle`, and a thread shows no pill, strip, or footer facts. `src/__tests__/shellBoundary.test.ts` fails when a shell file holds `git`, `worktree`, `branch`, `diff`, `checkout`, `commit`, `push`, or `permission`, also inside an identifier.

## Multi-server switching & Shortcuts

The mobile companion stores each paired server by its TLS certificate pin (`pairing.pin.<pin>` in iOS Keychain / Android EncryptedSharedPreferences, with backward compatibility for legacy name-keyed pairings), so multiple servers can pair cleanly even when each uses the default peer device name (`iphone`).

- **1 paired server:** launches straight into that app.
- **2+ paired servers:** cold launch opens the Home launcher grid (while keeping the last active server connected), and the header exposes the App Switcher sheet.
- **Deep links & iOS Shortcuts:** `helyx://server/<name>` (and optional `helyx://server/<name>?screen=<screenId>`) jumps directly into a paired app and screen, bypassing the Home launcher. Copy any app's Shortcut link from Settings or the App Switcher.

## Develop

Use Node 22 or later.

```sh
cd clients/mobile
npm install
npm run typecheck      # tsc --noEmit
npm test               # vitest run
npx expo start         # Expo Go, or a dev build
```

The app talks to the Helyx server over the thin native `HelyxFfi` UniFFI transport tunnel (`clients/rust/ffi`, `modules/helyx-ffi/`) and the shared TypeScript wire client in `clients/shared/wire/`. Running in Expo Go or web without a native build shows a native-build-required screen; unit tests drive `createWireMobileBridge` over an in-memory protocol-1 transport in `src/__tests__/fakeTransport.ts`.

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

To pair, start your server with `helyx dev --public` (or `helyx pair --client phone` for Helyx Code), then scan its QR code, paste the link, or open a `helyx://pair?link=…` URL on the phone. The app passes the fallback routes (`"r"`) that the link carries, and any routes that you type (for example a Tailscale address after a LAN one), to the tunnel. A `helyx://thread/<id>` URL opens a thread.

## Push notifications

The app requests notification permission after it connects. Push registration requires `EAS_PROJECT_ID` (and `EXPO_PUBLIC_EAS_PROJECT_ID` for OTA launches) at build time plus platform credentials.

## Over-the-air (OTA) updates

The mobile app supports signed JS-only OTA updates via `expo-updates` and `Helyx.MobileBundle`:

1. **Generate an RSA code-signing keypair** and place the private PEM at `<sessions_dir>/mobile_bundles/expo_signing.pem` (`0600`) on the server, and pass the public certificate path at native build time via `HELYX_UPDATES_CODE_SIGNING_CERT` alongside a CA-trusted HTTPS `HELYX_UPDATES_URL` (for example `https://<host>/ota/manifest` behind `tailscale serve`).
2. **Export and publish a bundle** from the server host:

```sh
# Bare shell:
cd clients/mobile && npx expo export --platform ios --output-dir /tmp/helyx-ios-export
# Or with a product entry (e.g. Helyx Code):
cd clients/mobile && HELYX_APP_ENTRY=../../apps/coding_agent/clients/mobile/App.tsx npx expo export --platform ios --output-dir /tmp/helyx-ios-export

helyx mobile publish --version 0.4.1 --runtime-version 0.4.0 --platform ios --export-dir /tmp/helyx-ios-export
```

OTA bundles ship JS-only changes (new fonts, images, native modules, or native storage/deep-link changes require a native build and a bumped `version` in `package.json`). Each server keeps one active OTA bundle across platforms (publishing an Android bundle replaces an active iOS bundle). After two consecutive launches that fail to stay healthy for 30 seconds, the app boots into safe mode (bare shell without product modules) with one-tap rollback and automatic server rollback.

## Limits of this slice

- The snapshot does not carry the effort or the permission mode of a session. The phone shows the values that it last set.
- The wire has no "always allow" for an approval and no conversation-only restore. The ask card and the restore menu show only what the wire can do.
- The route in use is the first route of the pairing, unless the connection line names another host.
- The fonts are Hanken Grotesk (bundled through `@expo-google-fonts`) and the mono font of the platform.
