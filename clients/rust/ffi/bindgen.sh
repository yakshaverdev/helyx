#!/usr/bin/env bash
# Generates Swift bindings for this crate into generated/ (untracked) by
# building the library and running the crate's uniffi-bindgen binary in library mode.
set -euo pipefail
cd "$(dirname "$0")"

mise exec -- cargo build --locked --features bindgen --lib
case "$(uname -s)" in
  Darwin) library=../target/debug/libhelyx_client_ffi.dylib ;;
  *) library=../target/debug/libhelyx_client_ffi.so ;;
esac

mise exec -- cargo run --locked --features bindgen --bin uniffi-bindgen -- \
  generate --library "$library" --language swift --out-dir generated
