#!/usr/bin/env bash
set -euo pipefail

# Builds a self-contained, relocatable Helyx Elixir/OTP runtime tarball:
#   helyx-runtime-<tag>-<triple>.tar.gz
#
# Contains:
#   - Relocatable Erlang/OTP 28 (docs/tests/unused apps stripped)
#   - Elixir 1.20.5 (elixir, elixirc, mix, ex_unit, logger, iex, eex)
#   - Pre-installed Hex & Rebar3 in `mix_home/`
#   - Prebuilt native `bin/helyx_watchdog` & `bin/helyx_quickjs` (+ `.src.sha256` & `licenses/quickjs-ng/`)
#   - Prebuilt native `bin/esbuild`
#   - `manifest.json`
#
# Usage:
#   scripts/build_runtime.sh --tag v0.1.5 --triple x86_64-unknown-linux-gnu --out-dir dist

TAG=""
TRIPLE=""
OUT_DIR="dist"

while [ $# -gt 0 ]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --triple) TRIPLE="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLED_DIR="${REPO_ROOT}/plugins/bundled"

if ! command -v erl >/dev/null 2>&1 || ! command -v elixir >/dev/null 2>&1 || ! command -v mix >/dev/null 2>&1; then
  echo "error: erl, elixir, and mix must be on PATH" >&2
  exit 1
fi

VERSION="$(cd "${REPO_ROOT}" && mix run --no-start --no-compile --no-deps-check -e 'IO.write(Mix.Project.config()[:version])')"
TAG="${TAG:-v${VERSION}}"

if [ -z "$TRIPLE" ]; then
  UNAME_S="$(uname -s)"
  UNAME_M="$(uname -m)"
  case "${UNAME_S}:${UNAME_M}" in
    Darwin:arm64|Darwin:aarch64) TRIPLE="aarch64-apple-darwin" ;;
    Darwin:x86_64) TRIPLE="x86_64-apple-darwin" ;;
    Linux:x86_64|Linux:amd64) TRIPLE="x86_64-unknown-linux-gnu" ;;
    Linux:aarch64|Linux:arm64) TRIPLE="aarch64-unknown-linux-gnu" ;;
    *) echo "error: unsupported host ${UNAME_S}/${UNAME_M}; pass --triple" >&2; exit 1 ;;
  esac
fi

OTP_ROOT="$(erl -noshell -eval 'io:put_chars(code:root_dir()), halt().')"
OTP_VER="$(erl -noshell -eval 'io:put_chars(erlang:system_info(otp_release)), halt().')"
ELIXIR_ROOT="$(elixir -e 'IO.write(Path.expand("../../..", Path.dirname(to_string(:code.which(:elixir)))))')"
ELIXIR_VER="$(elixir -e 'IO.write(System.version())')"

ROOT_NAME="helyx-runtime-${TAG}-${TRIPLE}"
STAGE_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/helyx-runtime-build.XXXXXX")"
trap 'rm -rf "$STAGE_PARENT"' EXIT
STAGE="${STAGE_PARENT}/${ROOT_NAME}"

mkdir -p "${STAGE}/otp" "${STAGE}/elixir" "${STAGE}/mix_home" "${STAGE}/bin" "${STAGE}/licenses/quickjs-ng"

echo "==> Building native helpers (helyx_watchdog, helyx_quickjs) and installing esbuild in ${BUNDLED_DIR}"
(
  cd "${BUNDLED_DIR}"
  MIX_ENV=dev mix deps.get --check-locked
  MIX_ENV=dev mix compile
)

WATCHDOG_BIN="${BUNDLED_DIR}/priv/helyx_watchdog"
WATCHDOG_SRC="${BUNDLED_DIR}/c_src/helyx_watchdog.c"
QUICKJS_BIN="${BUNDLED_DIR}/priv/helyx_quickjs"
QUICKJS_SRC="${BUNDLED_DIR}/c_src/helyx_quickjs.c"
QUICKJS_H="${BUNDLED_DIR}/c_src/quickjs/quickjs.h"
QUICKJS_C="${BUNDLED_DIR}/c_src/quickjs/quickjs-amalgam.c"

for bin in "${WATCHDOG_BIN}" "${QUICKJS_BIN}"; do
  if [ ! -x "${bin}" ]; then
    echo "error: missing compiled native helper at ${bin}" >&2
    exit 1
  fi
done

cp "${WATCHDOG_BIN}" "${STAGE}/bin/helyx_watchdog"
chmod 0755 "${STAGE}/bin/helyx_watchdog"
cp "${QUICKJS_BIN}" "${STAGE}/bin/helyx_quickjs"
chmod 0755 "${STAGE}/bin/helyx_quickjs"
cp "${BUNDLED_DIR}/c_src/quickjs/LICENSE" "${STAGE}/licenses/quickjs-ng/LICENSE"

python3 - "${QUICKJS_C}" "${STAGE}/licenses/quickjs-ng/UNICODE-LICENSE" <<'PY'
import re, sys
src, out = sys.argv[1], sys.argv[2]
text = open(src, "r", encoding="utf-8").read()
match = re.search(r"/\*\s*(UNICODE LICENSE V3.*?)\*/", text, re.S)
if not match:
    sys.exit("error: UNICODE LICENSE V3 notice not found in quickjs-amalgam.c")
open(out, "w", encoding="utf-8").write(match.group(1).strip() + "\n")
PY

python3 - "${STAGE}/bin/helyx_watchdog.src.sha256" "${WATCHDOG_SRC}" <<'PY'
import hashlib, sys
out, src = sys.argv[1], sys.argv[2]
digest = hashlib.sha256(open(src, "rb").read()).hexdigest()
open(out, "w", encoding="utf-8").write(digest + "\n")
PY

python3 - "${STAGE}/bin/helyx_quickjs.src.sha256" "${QUICKJS_SRC}" "${QUICKJS_H}" "${QUICKJS_C}" <<'PY'
import hashlib, sys
out, paths = sys.argv[1], sys.argv[2:]
parts = "".join(hashlib.sha256(open(p, "rb").read()).hexdigest() + "\n" for p in paths)
digest = hashlib.sha256(parts.encode("utf-8")).hexdigest()
open(out, "w", encoding="utf-8").write(digest + "\n")
PY

echo "==> Installing prebuilt esbuild binary into runtime bin/"
(
  cd "${BUNDLED_DIR}"
  HELYX_ESBUILD_DEST="${STAGE}/bin/esbuild" MIX_ENV=dev mix run --no-start -e '
    unless File.regular?(Esbuild.bin_path()) do
      Esbuild.install()
    end
    File.cp!(Esbuild.bin_path(), System.fetch_env!("HELYX_ESBUILD_DEST"))
  '
)
chmod 0755 "${STAGE}/bin/esbuild"

echo "==> Copying Erlang/OTP (${OTP_VER}) from ${OTP_ROOT}"
cp -RP "${OTP_ROOT}/." "${STAGE}/otp/"

# Strip bulky OTP apps and source/doc trees unneeded for Helyx products.
STRIP_OTP_APPS=(
  wx megaco diameter snmp observer debugger et reltool common_test
  edoc erl_docgen eldap ftp tftp jinterface odbc dialyzer
)
for app in "${STRIP_OTP_APPS[@]}"; do
  rm -rf "${STAGE}/otp/lib/${app}-"*
done
rm -rf "${STAGE}/otp/misc" "${STAGE}/otp/doc" "${STAGE}/otp/man"
find "${STAGE}/otp/lib" -maxdepth 2 -type d \( -name src -o -name doc -o -name examples -o -name test \) -exec rm -rf {} +

# Ensure otp/bin/{erl,start} and otp/erts-*/bin/{erl,start} resolve ROOTDIR dynamically at runtime.
patch_rootdir() {
  local script="$1"
  local rel="$2"
  if [ -f "$script" ]; then
    python3 - "$script" "$rel" <<'PY'
import re, sys
path, rel = sys.argv[1], sys.argv[2]
text = open(path, "r", encoding="utf-8").read()
patched = re.sub(
    r'(?m)^([ \t]*)ROOTDIR="[^"]*"$',
    lambda m: f'{m.group(1)}ROOTDIR="$(cd "${{progdir}}/{rel}" && pwd)"',
    text,
)
open(path, "w", encoding="utf-8").write(patched)
PY
    chmod 0755 "$script"
  fi
}

patch_rootdir "${STAGE}/otp/bin/erl" ".."
patch_rootdir "${STAGE}/otp/bin/start" ".."
for erts_bin in "${STAGE}/otp"/erts-*/bin; do
  patch_rootdir "${erts_bin}/erl" "../.."
  patch_rootdir "${erts_bin}/start" "../.."
done

echo "==> Copying Elixir (${ELIXIR_VER}) from ${ELIXIR_ROOT}"
cp -RP "${ELIXIR_ROOT}/bin" "${STAGE}/elixir/bin"
cp -RP "${ELIXIR_ROOT}/lib" "${STAGE}/elixir/lib"
find "${STAGE}/elixir/lib" -maxdepth 2 -type d \( -name src -o -name doc -o -name test \) -exec rm -rf {} +

echo "==> Installing Hex & Rebar3 into runtime mix_home"
MIX_HOME="${STAGE}/mix_home" HEX_HOME="${STAGE_PARENT}/hex_home" \
  PATH="${STAGE}/elixir/bin:${STAGE}/otp/bin:${PATH}" \
  mix local.hex --force --if-missing
MIX_HOME="${STAGE}/mix_home" HEX_HOME="${STAGE_PARENT}/hex_home" \
  PATH="${STAGE}/elixir/bin:${STAGE}/otp/bin:${PATH}" \
  mix local.rebar --force --if-missing

echo "==> Writing manifest.json"
python3 - "${STAGE}/manifest.json" "${VERSION}" "${TAG}" "${TRIPLE}" "${ELIXIR_VER}" "${OTP_VER}" <<'PY'
import json, sys
out, version, tag, triple, elixir_ver, otp_ver = sys.argv[1:]
manifest = {
    "version": version,
    "tag": tag,
    "triple": triple,
    "elixir": elixir_ver,
    "otp": otp_ver,
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, sort_keys=True)
    f.write("\n")
PY

echo "==> Verifying dynamic library portability"
if [ "$(uname -s)" = "Darwin" ]; then
  while IFS= read -r -d '' dylib; do
    install_id="$(otool -D "$dylib" 2>/dev/null | sed -n '2p' || true)"
    if printf '%s\n' "$install_id" | grep -Eq '/opt/homebrew|/usr/local|/Users/'; then
      install_name_tool -id "@loader_path/$(basename "$dylib")" "$dylib"
      codesign --force --sign - "$dylib"
    fi
  done < <(find "${STAGE}" -type f \( -name '*.so' -o -name '*.dylib' \) -print0)

  BAD_DYLIBS=""
  while IFS= read -r -d '' bin; do
    bad="$(otool -L "$bin" 2>/dev/null | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/Users/' || true)"
    if [ -n "$bad" ]; then
      BAD_DYLIBS="${BAD_DYLIBS}${bin}:
${bad}
"
    fi
  done < <(find "${STAGE}" -type f \( -name '*.so' -o -name '*.dylib' -o -name 'beam.smp' -o -name 'helyx_watchdog' -o -name 'helyx_quickjs' -o -name 'esbuild' \) -print0)

  if [ -n "${BAD_DYLIBS}" ]; then
    echo "error: non-portable macOS dylib references found:" >&2
    printf '%s' "${BAD_DYLIBS}" >&2
    exit 1
  fi
else
  MISSING_LIBS="$(
    find "${STAGE}" -type f \( -name '*.so' -o -name 'beam.smp' -o -name 'helyx_watchdog' -o -name 'helyx_quickjs' -o -name 'esbuild' \) \
      -exec ldd {} + 2>/dev/null \
      | grep 'not found' || true
  )"
  if [ -n "${MISSING_LIBS}" ]; then
    echo "error: unresolved shared library references found:" >&2
    echo "${MISSING_LIBS}" >&2
    exit 1
  fi
fi

mkdir -p "${OUT_DIR}"
ARCHIVE="${OUT_DIR}/${ROOT_NAME}.tar.gz"
COPYFILE_DISABLE=1 tar -C "${STAGE_PARENT}" -czf "${ARCHIVE}" "${ROOT_NAME}"
SIZE="$(du -h "${ARCHIVE}" | cut -f1)"
echo "==> Built ${ARCHIVE} (${SIZE})"
