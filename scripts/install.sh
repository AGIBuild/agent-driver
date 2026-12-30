#!/usr/bin/env bash
# Zero-dependency macOS Apple Silicon (arm64) installer for agent-driver.
# Downloads a GitHub Release tarball, verifies SHA-256, strips quarantine, and installs to the fixed TCC-preserving App Bundle path.
set -euo pipefail

REPO="${AGENT_DRIVER_REPO:-agibuild/agent-driver}"
VERSION="${AGENT_DRIVER_VERSION:-latest}"
BASE_DIR="${AGENT_DRIVER_BASE_DIR:-$HOME/Library/Caches/agibuild/agent-driver}"
APP_DIR="$BASE_DIR/AgentDriver.app"
BIN_DIR="${AGENT_DRIVER_BIN_DIR:-$HOME/.local/bin}"

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "ERROR: agent-driver supports macOS Apple Silicon (arm64) only." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ "$VERSION" == "latest" ]]; then
  DOWNLOAD_BASE="https://github.com/${REPO}/releases/latest/download"
else
  DOWNLOAD_BASE="https://github.com/${REPO}/releases/download/${VERSION}"
fi

ARCHIVE="agent-driver-darwin-arm64.tar.gz"
CHECKSUM="agent-driver-darwin-arm64.tar.gz.sha256"

echo "[install] Downloading ${ARCHIVE} from ${REPO} (${VERSION})..."
curl -fsSL --proto '=https' --tlsv1.2 "${DOWNLOAD_BASE}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}"
curl -fsSL --proto '=https' --tlsv1.2 "${DOWNLOAD_BASE}/${CHECKSUM}" -o "${TMP_DIR}/${CHECKSUM}"

echo "[install] Verifying SHA-256 checksum..."
EXPECTED_SHA="$(awk '{print $1}' "${TMP_DIR}/${CHECKSUM}")"
ACTUAL_SHA="$(shasum -a 256 "${TMP_DIR}/${ARCHIVE}" | awk '{print $1}')"
if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
  echo "ERROR: SHA-256 mismatch (expected=${EXPECTED_SHA}, actual=${ACTUAL_SHA}). Aborting." >&2
  exit 1
fi

mkdir -p "$BASE_DIR" "$BIN_DIR"
tar -xzf "${TMP_DIR}/${ARCHIVE}" -C "${TMP_DIR}"

if [[ ! -d "${TMP_DIR}/AgentDriver.app" ]]; then
  echo "ERROR: Release archive missing AgentDriver.app bundle." >&2
  exit 1
fi

xattr -dr com.apple.quarantine "${TMP_DIR}/AgentDriver.app" 2>/dev/null || true

# Atomic swap preserving fixed APP_DIR path
STAGE_APP="${BASE_DIR}/AgentDriver.app.new.$$"
rm -rf "$STAGE_APP"
mv "${TMP_DIR}/AgentDriver.app" "$STAGE_APP"
rm -rf "$APP_DIR"
mv "$STAGE_APP" "$APP_DIR"
chmod 755 "$APP_DIR/Contents/MacOS/agent-driver"
ln -sf "$APP_DIR/Contents/MacOS/agent-driver" "$BIN_DIR/agent-driver"

echo "[install] Installed AgentDriver.app -> $APP_DIR"
echo "[install] CLI symlink -> $BIN_DIR/agent-driver"
echo "[install] Next step: run 'agent-driver doctor --pretty' (or 'agent-driver grant --wait-sec 120')"
