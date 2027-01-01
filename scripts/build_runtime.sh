#!/usr/bin/env bash
set -euo pipefail

# Builds a self-contained, relocatable Helyx server runtime tarball:
#   helyx-runtime-<tag>-<triple>.tar.gz
#
# Contains:
#   - Relocatable Erlang/OTP 28 (docs/tests/unused apps stripped)
#   - Elixir 1.20.5 (elixir, elixirc, mix, ex_unit, logger, iex, eex)
#   - Pre-installed Hex & Rebar3 (for escape-hatch custom Mix deps)
#   - Pre-compiled framework OTP apps (`helyx`, `helyx_plugins`, `exqlite` NIF,
#     `helyx_watchdog`, `bandit`, `req`, `tz`, `esbuild`, etc.)
#   - Native `esbuild` binary in `bin/esbuild`
#   - `boot.exs` bootstrap script for fast zero-Mix product startup
#
# Usage:
#   scripts/build_runtime.sh --tag v0.1.4 --triple x86_64-unknown-linux-gnu --out-dir dist

TAG=""
TRIPLE=""
OUT_DIR="dist"

while [ $# -gt 0 ]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --triple) TRIPLE="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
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

mkdir -p "${STAGE}/otp" "${STAGE}/elixir" "${STAGE}/mix_home" "${STAGE}/framework/lib" "${STAGE}/bin"

echo "==> Compiling bundled framework (MIX_ENV=dev) in ${BUNDLED_DIR}"
(
  cd "${BUNDLED_DIR}"
  MIX_ENV=dev mix deps.get --check-locked
  MIX_ENV=dev mix compile
)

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

echo "==> Assembling precompiled framework apps"
FRAMEWORK_APPS_FILE="${STAGE_PARENT}/framework_apps.json"
(
  cd "${BUNDLED_DIR}"
  HELYX_STAGE_LIB="${STAGE}/framework/lib" HELYX_APPS_OUT="${FRAMEWORK_APPS_FILE}" MIX_ENV=dev mix run --no-start -e '
    stage_lib = System.fetch_env!("HELYX_STAGE_LIB")
    otp_lib = Path.expand("lib", to_string(:code.root_dir()))
    elixir_lib = Path.expand("../..", Path.dirname(to_string(:code.which(:elixir))))

    # Collect transitive runtime OTP applications starting from :helyx and :helyx_plugins.
    walk = fn walk, queue, seen ->
      case queue do
        [] ->
          seen

        [app | rest] ->
          if MapSet.member?(seen, app) do
            walk.(walk, rest, seen)
          else
            case Application.load(app) do
              res when res == :ok or elem(res, 1) == {:already_loaded, app} ->
                optional = MapSet.new(Application.spec(app, :optional_applications) || [])

                deps =
                  ((Application.spec(app, :applications) || []) ++
                     (Application.spec(app, :included_applications) || []))
                  |> Enum.reject(&MapSet.member?(optional, &1))

                walk.(walk, rest ++ deps, MapSet.put(seen, app))

              _ ->
                walk.(walk, rest, seen)
            end
          end
      end
    end

    all_apps = walk.(walk, [:helyx, :helyx_plugins], MapSet.new())
    build_lib = Path.join(Mix.Project.build_path(), "lib")

    copied =
      all_apps
      |> Enum.sort()
      |> Enum.flat_map(fn app ->
        app_str = Atom.to_string(app)
        src = Path.join(build_lib, app_str)
        ebin = Path.join(src, "ebin")

        if File.dir?(ebin) do
          dest = Path.join(stage_lib, app_str)
          File.mkdir_p!(dest)
          {_, 0} = System.cmd("cp", ["-RL", ebin, Path.join(dest, "ebin")])

          priv = Path.join(src, "priv")
          if File.dir?(priv) do
            {_, 0} = System.cmd("cp", ["-RL", priv, Path.join(dest, "priv")])
          end

          [app_str]
        else
          # Verify it lives in OTP or Elixir stdlib
          case :code.lib_dir(app) do
            {:error, _} ->
              raise "missing compiled app #{app_str} in #{build_lib}"
            dir ->
              dir_str = dir |> to_string() |> Path.expand()
              if not (String.starts_with?(dir_str, otp_lib) or String.starts_with?(dir_str, elixir_lib)) do
                raise "unexpected app location for #{app_str}: #{dir_str}"
              end
              []
          end
        end
      end)

    File.write!(System.fetch_env!("HELYX_APPS_OUT"), JSON.encode!(copied))
  '
)
FRAMEWORK_APPS_JSON="$(cat "${FRAMEWORK_APPS_FILE}")"

# Verify critical native artifacts exist inside framework/lib.
if ! ls "${STAGE}/framework/lib/exqlite/priv"/sqlite3_nif.* >/dev/null 2>&1; then
  echo "error: missing precompiled exqlite NIF in framework/lib/exqlite/priv" >&2
  exit 1
fi
if [ ! -x "${STAGE}/framework/lib/helyx_plugins/priv/helyx_watchdog" ]; then
  echo "error: missing precompiled helyx_watchdog in framework/lib/helyx_plugins/priv" >&2
  exit 1
fi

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

echo "==> Writing compile.exs, boot.exs, and manifest.json"
cat > "${STAGE}/compile.exs" <<'EXS'
# Helyx prebuilt-runtime product compiler.
# Starts Mix (:dev), registers the product ebin/priv for Application.app_dir/2,
# and loads config/config.exs before compiling lib/**/*.ex so Mix.env() and
# Application.compile_env/3 match `mix compile`.
# Usage: ERL_LIBS=<runtime>/framework/lib elixir compile.exs <project_dir> <out_ebin> <sources...>

[project_dir, out_ebin | sources] = System.argv()
{:ok, _} = Application.ensure_all_started(:mix)
Mix.env(:dev)

:code.add_patha(String.to_charlist(out_ebin))
app_name = out_ebin |> Path.dirname() |> Path.basename()

if File.regular?(Path.join(out_ebin, "#{app_name}.app")) do
  _ = Application.load(String.to_atom(app_name))
end

config_path = Path.join([project_dir, "config", "config.exs"])

if File.regular?(config_path) do
  config_path
  |> Config.Reader.read!(env: :dev, target: :host)
  |> Application.put_all_env(persistent: true)
end

Code.compiler_options(ignore_module_conflict: true)

case Kernel.ParallelCompiler.compile_to_path(sources, out_ebin, return_diagnostics: true) do
  {:ok, _modules, _warnings} ->
    :ok

  {:error, _errors, _warnings} ->
    System.halt(1)
end
EXS

cat > "${STAGE}/boot.exs" <<'EXS'
# Helyx prebuilt-runtime product bootstrapper.
# Usage: ERL_LIBS=<runtime>/framework/lib elixir --no-halt -pa <app_ebin> boot.exs <app> <project_dir>

[app_str, project_dir] = System.argv()
app = String.to_atom(app_str)
{:ok, _} = Application.ensure_all_started(:mix)
Mix.env(:dev)

config_dir = Path.join(project_dir, "config")
config_path = Path.join(config_dir, "config.exs")
runtime_path = Path.join(config_dir, "runtime.exs")

cfg =
  if File.regular?(config_path) do
    Config.Reader.read!(config_path, env: :dev, target: :host)
  else
    []
  end

Application.put_all_env(cfg, persistent: true)

final_cfg =
  if File.regular?(runtime_path) do
    runtime_cfg = Config.Reader.read!(runtime_path, env: :dev, target: :host)
    merged = Config.Reader.merge(cfg, runtime_cfg)
    Application.put_all_env(merged, persistent: true)
    merged
  else
    cfg
  end

if logger_cfg = final_cfg[:logger] do
  Logger.configure(logger_cfg)
end

case Application.ensure_all_started(app) do
  {:ok, _started} ->
    :ok

  {:error, {failed_app, reason}} ->
    IO.puts(:stderr, "Failed to start #{inspect(failed_app)}: #{inspect(reason)}")
    System.halt(1)
end
EXS

python3 - "${STAGE}/manifest.json" "${VERSION}" "${TAG}" "${TRIPLE}" "${ELIXIR_VER}" "${OTP_VER}" "${FRAMEWORK_APPS_JSON}" <<'PY'
import json, sys
out, version, tag, triple, elixir_ver, otp_ver, apps_json = sys.argv[1:]
manifest = {
    "version": version,
    "tag": tag,
    "triple": triple,
    "elixir": elixir_ver,
    "otp": otp_ver,
    "framework_apps": json.loads(apps_json),
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, sort_keys=True)
    f.write("\n")
PY

echo "==> Verifying dynamic library portability"
if [ "$(uname -s)" = "Darwin" ]; then
  # Normalize build-host dylib install names (e.g., precompiled exqlite NIFs) and re-sign ad-hoc.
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
  done < <(find "${STAGE}" -type f \( -name '*.so' -o -name '*.dylib' -o -name 'beam.smp' -o -name 'helyx_watchdog' -o -name 'esbuild' \) -print0)

  if [ -n "${BAD_DYLIBS}" ]; then
    echo "error: non-portable macOS dylib references found:" >&2
    printf '%s' "${BAD_DYLIBS}" >&2
    exit 1
  fi
else
  MISSING_LIBS="$(
    find "${STAGE}" -type f \( -name '*.so' -o -name 'beam.smp' -o -name 'helyx_watchdog' -o -name 'esbuild' \) \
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
