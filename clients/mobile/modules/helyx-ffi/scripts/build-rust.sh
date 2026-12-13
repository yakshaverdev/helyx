#!/usr/bin/env bash
# Builds the Rust client kit (clients/rust/ffi) for the phone and generates
# its UniFFI bindings into the Expo module. Nothing it writes is committed.
#
#   scripts/build-rust.sh ios       iOS device and Simulator: an XCFramework and Swift
#   scripts/build-rust.sh android   Android arm64 and x86_64: .so files and Kotlin
#   scripts/build-rust.sh all       both (the default)
#
# Needs: rustup targets aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios (iOS, on macOS
# with Xcode), aarch64-linux-android x86_64-linux-android and cargo-ndk with
# ANDROID_NDK_HOME (Android). Set PROFILE=debug for a faster build.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
rust="$(cd "$here/../../../rust" && pwd)"
profile="${PROFILE:-release}"
platform="${1:-all}"
cargo_flags=(--locked -p helyx-client-ffi)
[ "$profile" = release ] && cargo_flags+=(--release)

# The repository pins its toolchain with mise; use it when it is installed.
cargo() {
  if command -v mise >/dev/null 2>&1; then mise exec -- cargo "$@"; else command cargo "$@"; fi
}

# The generator reads the metadata of a library built for this host.
host_library() {
  (cd "$rust" && cargo build --locked -p helyx-client-ffi --features bindgen --lib) >&2
  case "$(uname -s)" in
    Darwin) echo "$rust/target/debug/libhelyx_client_ffi.dylib" ;;
    *) echo "$rust/target/debug/libhelyx_client_ffi.so" ;;
  esac
}

bindgen() {
  local language="$1" out="$2" library
  library="$(host_library)"
  (cd "$rust/ffi" && cargo run --locked --features bindgen --bin uniffi-bindgen -- \
    generate --library "$library" --language "$language" --out-dir "$out")
}

build_ios() {
  local gen="$here/ios/Generated" tmp
  tmp="$(mktemp -d)"
  rm -rf "$gen" && mkdir -p "$gen"
  for target in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios; do
    echo "==> cargo $target ($profile)"
    (cd "$rust" && cargo build "${cargo_flags[@]}" --target "$target")
  done
  # One XCFramework slice per platform: the Simulator slice holds arm64 and x86_64,
  # because a generic Simulator build compiles both architectures.
  # CocoaPods needs the same library file name in every slice.
  echo "==> lipo simulator"
  mkdir -p "$tmp/sim"
  lipo -create \
    "$rust/target/aarch64-apple-ios-sim/$profile/libhelyx_client_ffi.a" \
    "$rust/target/x86_64-apple-ios/$profile/libhelyx_client_ffi.a" \
    -output "$tmp/sim/libhelyx_client_ffi.a"
  echo "==> uniffi-bindgen swift"
  bindgen swift "$tmp"
  cp "$tmp/helyx_client_ffi.swift" "$gen/"
  mkdir -p "$tmp/headers"
  cp "$tmp/helyx_client_ffiFFI.h" "$tmp/headers/"
  # The Clang importer finds a module map named module.modulemap.
  cp "$tmp/helyx_client_ffiFFI.modulemap" "$tmp/headers/module.modulemap"
  echo "==> xcframework"
  xcodebuild -create-xcframework \
    -library "$rust/target/aarch64-apple-ios/$profile/libhelyx_client_ffi.a" -headers "$tmp/headers" \
    -library "$tmp/sim/libhelyx_client_ffi.a" -headers "$tmp/headers" \
    -output "$gen/HelyxClientFfi.xcframework"
  rm -rf "$tmp"
}

build_android() {
  local gen="$here/android/Generated"
  rm -rf "$gen" && mkdir -p "$gen/jniLibs" "$gen/kotlin"
  echo "==> cargo ndk arm64-v8a x86_64 ($profile)"
  (cd "$rust" && cargo ndk -t arm64-v8a -t x86_64 -o "$gen/jniLibs" build "${cargo_flags[@]}")
  echo "==> uniffi-bindgen kotlin"
  bindgen kotlin "$gen/kotlin"
}

case "$platform" in
  ios) build_ios ;;
  android) build_android ;;
  all)
    if [ "$(uname -s)" = Darwin ]; then
      build_ios
    else
      echo "==> skip iOS: it needs macOS and Xcode"
    fi
    build_android
    ;;
  *) echo "usage: $0 [ios|android|all]" >&2; exit 2 ;;
esac
echo "==> done"
