#!/bin/sh
set -eu

REPO="${HELYX_REPO:-yakshaverdev/helyx}"
BIN_DIR="${HELYX_BIN_DIR:-$HOME/.local/bin}"
VERSION="${HELYX_VERSION:-latest}"

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "error: required command not found: $1" >&2
    exit 1
  fi
}

need_cmd curl
need_cmd tar
need_cmd awk
need_cmd uname

detect_os() {
  case "$(uname -s)" in
    Darwin) echo "apple-darwin" ;;
    Linux) echo "unknown-linux-musl" ;;
    *)
      echo "error: unsupported OS: $(uname -s) (supported: macOS, Linux)" >&2
      exit 1
      ;;
  esac
}

detect_arch() {
  case "$(uname -m)" in
    arm64 | aarch64) echo "aarch64" ;;
    x86_64 | amd64) echo "x86_64" ;;
    *)
      echo "error: unsupported architecture: $(uname -m) (supported: arm64/aarch64, x86_64)" >&2
      exit 1
      ;;
  esac
}

resolve_tag() {
  if [ "$VERSION" = "latest" ]; then
    effective_url="$(curl -fsSL --proto '=https' --tlsv1.2 -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")"
    tag="${effective_url##*/}"
    if [ -z "$tag" ] || [ "$tag" = "releases" ] || [ "$tag" = "latest" ]; then
      echo "error: could not resolve latest release tag for ${REPO}" >&2
      exit 1
    fi
  else
    case "$VERSION" in
      v* | cli-v*) tag="$VERSION" ;;
      *) tag="v${VERSION}" ;;
    esac
  fi

  case "$tag" in
    *[!A-Za-z0-9._-]* | "")
      echo "error: invalid release tag: $tag" >&2
      exit 1
      ;;
  esac

  printf '%s' "$tag"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  else
    echo "error: neither sha256sum nor shasum found to verify download" >&2
    exit 1
  fi
}

os="$(detect_os)"
arch="$(detect_arch)"
triple="${arch}-${os}"
tag="$(resolve_tag)"
archive="helyx-${tag}-${triple}.tar.gz"
base_url="https://github.com/${REPO}/releases/download/${tag}"

tmpdir="$(mktemp -d)"
tmp_target=""
cleanup() {
  if [ -n "$tmp_target" ] && [ -e "$tmp_target" ]; then
    rm -f "$tmp_target"
  fi
  rm -rf "$tmpdir"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

echo "Installing helyx (${tag}, ${triple})..."
curl -fsSL --proto '=https' --tlsv1.2 -o "${tmpdir}/${archive}" "${base_url}/${archive}"
curl -fsSL --proto '=https' --tlsv1.2 -o "${tmpdir}/SHA256SUMS.txt" "${base_url}/SHA256SUMS.txt"

expected_sha="$(awk -v f="$archive" '$2 == f || $2 == "*" f { print $1; exit }' "${tmpdir}/SHA256SUMS.txt")"
if [ -z "$expected_sha" ]; then
  echo "error: ${archive} not found in SHA256SUMS.txt" >&2
  exit 1
fi

actual_sha="$(sha256_file "${tmpdir}/${archive}")"
if [ "$actual_sha" != "$expected_sha" ]; then
  echo "error: checksum mismatch for ${archive}" >&2
  echo "  expected: ${expected_sha}" >&2
  echo "  actual:   ${actual_sha}" >&2
  exit 1
fi

tar -xzf "${tmpdir}/${archive}" -C "$tmpdir"
extracted_bin="${tmpdir}/helyx-${tag}-${triple}/helyx"
if [ ! -f "$extracted_bin" ]; then
  echo "error: expected binary missing from archive: ${extracted_bin}" >&2
  exit 1
fi

mkdir -p "$BIN_DIR"
if [ -d "${BIN_DIR}/helyx" ]; then
  echo "error: destination path is a directory: ${BIN_DIR}/helyx" >&2
  exit 1
fi
tmp_target="${BIN_DIR}/.helyx.tmp.$$"
cp "$extracted_bin" "$tmp_target"
chmod 0755 "$tmp_target"

# Verify the staged binary runs cleanly before replacing an existing installation.
ver_out="$("$tmp_target" --version)"
mv -f "$tmp_target" "${BIN_DIR}/helyx"
tmp_target=""

echo "Installed: ${BIN_DIR}/helyx (${ver_out})"

case ":${PATH:-}:" in
  *":${BIN_DIR}:"*) ;;
  *)
    echo ""
    echo "Add ${BIN_DIR} to your PATH:"
    echo "  export PATH=\"${BIN_DIR}:\$PATH\""
    ;;
esac
