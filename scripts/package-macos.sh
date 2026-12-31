#!/usr/bin/env bash
# Builds and packages the self-contained macOS arm64 installer archive (AgentDriver.app + install.sh + SHA-256).
# Shared by local packaging, CI artifact builds, and GitHub Releases.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${AGENT_DRIVER_DIST_DIR:-$ROOT_DIR/dist}"
VERSION="${AGENT_DRIVER_VERSION:-0.2.0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --out-dir=*) OUT_DIR="${1#*=}"; shift ;;
    --version) VERSION="$2"; shift 2 ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    -h|--help)
      cat <<'HELP'
Usage: scripts/package-macos.sh [--out-dir <dir>] [--version <ver>]

Outputs:
  <out-dir>/agent-driver-darwin-arm64.tar.gz          (AgentDriver.app + install.sh + driver.version)
  <out-dir>/agent-driver-darwin-arm64.tar.gz.sha256
  <out-dir>/install.sh
HELP
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option '$1'. Run with --help." >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "ERROR: agent-driver macOS packaging requires Darwin arm64 (Apple Silicon)." >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

AGENT_DRIVER_VERSION="$VERSION" \
AGENT_DRIVER_APP_DIR="$STAGE_DIR/AgentDriver.app" \
AGENT_DRIVER_BIN_DIR="$STAGE_DIR/bin" \
  "$ROOT_DIR/scripts/build-macos.sh"

cp "$ROOT_DIR/scripts/install.sh" "$STAGE_DIR/install.sh"
chmod 755 "$STAGE_DIR/install.sh"

ARCHIVE_NAME="agent-driver-darwin-arm64.tar.gz"
ARCHIVE_PATH="$OUT_DIR/$ARCHIVE_NAME"
CHECKSUM_PATH="$OUT_DIR/${ARCHIVE_NAME}.sha256"

COPYFILE_DISABLE=1 tar -czf "$ARCHIVE_PATH" -C "$STAGE_DIR" AgentDriver.app install.sh driver.version
(cd "$OUT_DIR" && shasum -a 256 "$ARCHIVE_NAME" > "${ARCHIVE_NAME}.sha256")
(cd "$OUT_DIR" && shasum -a 256 -c "${ARCHIVE_NAME}.sha256" >/dev/null)

cp "$ROOT_DIR/scripts/install.sh" "$OUT_DIR/install.sh"
chmod 755 "$OUT_DIR/install.sh"

FULL_VER="$(cat "$STAGE_DIR/driver.version")"
SHA="$(awk '{print $1}' "$CHECKSUM_PATH")"
SIZE_BYTES="$(stat -f '%z' "$ARCHIVE_PATH")"

echo "[ok] archive=$ARCHIVE_PATH"
echo "[ok] sha256=$SHA"
echo "[ok] bytes=$SIZE_BYTES"
echo "[ok] version=$FULL_VER"
