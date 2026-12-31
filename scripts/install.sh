#!/usr/bin/env bash
# Zero-dependency macOS Apple Silicon (arm64) installer for agent-driver.
# Supports: online GitHub Release (including `curl ... | bash`), local `--archive` tarball,
# extracted tarball (`./install.sh` next to AgentDriver.app), and repo source-build fallback.
set -euo pipefail

REPO="${AGENT_DRIVER_REPO:-AGIBuild/agent-driver}"
VERSION="${AGENT_DRIVER_VERSION:-latest}"
BASE_DIR="${AGENT_DRIVER_BASE_DIR:-$HOME/Library/Caches/agibuild/agent-driver}"
APP_DIR="$BASE_DIR/AgentDriver.app"
BIN_DIR="${AGENT_DRIVER_BIN_DIR:-$HOME/.local/bin}"

RUN_GRANT=0
WITH_VISION=0
ADD_PATH=1
LOCAL_ARCHIVE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --grant) RUN_GRANT=1; shift ;;
    --with-vision) RUN_GRANT=1; WITH_VISION=1; shift ;;
    --no-path) ADD_PATH=0; shift ;;
    --archive) LOCAL_ARCHIVE="$2"; shift 2 ;;
    --archive=*) LOCAL_ARCHIVE="${1#*=}"; shift ;;
    --version) VERSION="$2"; shift 2 ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    -h|--help)
      cat <<'HELP'
Usage: install.sh [--grant] [--with-vision] [--no-path] [--version <tag>] [--archive <tar.gz>]

Defaults: install AgentDriver.app to ~/Library/Caches/agibuild/agent-driver/, link ~/.local/bin/agent-driver, ensure PATH.
  --grant            Run one-time macOS Accessibility + Input Monitoring authorization
  --with-vision      Same as --grant, plus Screen Recording for local Vision OCR
  --no-path          Do not modify shell profile PATH
  --version <tag>    Install specific GitHub Release tag (default: latest)
  --archive <path>   Install offline from a local agent-driver-darwin-arm64.tar.gz archive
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
  echo "ERROR: agent-driver supports macOS Apple Silicon (arm64) only." >&2
  exit 1
fi

SCRIPT_PATH="${BASH_SOURCE[0]:-}"
SCRIPT_DIR=""
REPO_ROOT=""
if [[ -n "$SCRIPT_PATH" && -f "$SCRIPT_PATH" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
  REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

install_bundle_dir() {
  local src_app="$1"
  local src_ver_file="${2:-}"
  if [[ ! -d "$src_app" ]]; then
    echo "ERROR: Installer payload missing AgentDriver.app bundle." >&2
    exit 1
  fi
  mkdir -p "$BASE_DIR" "$BIN_DIR"
  local stage_app="${BASE_DIR}/AgentDriver.app.new.$$"
  rm -rf "$stage_app"
  cp -R "$src_app" "$stage_app"
  xattr -dr com.apple.quarantine "$stage_app" 2>/dev/null || true
  chmod 755 "$stage_app/Contents/MacOS/agent-driver"
  rm -rf "$APP_DIR"
  mv "$stage_app" "$APP_DIR"
  ln -sf "$APP_DIR/Contents/MacOS/agent-driver" "$BIN_DIR/agent-driver"
  if [[ -n "$src_ver_file" && -f "$src_ver_file" ]]; then
    cp "$src_ver_file" "$BASE_DIR/driver.version"
  fi
}

install_tarball() {
  local archive_file="$1"
  local checksum_file="${2:-}"
  if [[ -n "$checksum_file" && -f "$checksum_file" ]]; then
    local expected_sha actual_sha
    expected_sha="$(awk '{print $1}' "$checksum_file")"
    actual_sha="$(shasum -a 256 "$archive_file" | awk '{print $1}')"
    if [[ -z "$expected_sha" || "$expected_sha" != "$actual_sha" ]]; then
      echo "ERROR: SHA-256 mismatch (expected=${expected_sha}, actual=${actual_sha})." >&2
      exit 1
    fi
  fi
  tar -xzf "$archive_file" -C "$TMP_DIR"
  install_bundle_dir "${TMP_DIR}/AgentDriver.app" "${TMP_DIR}/driver.version"
}

ARCHIVE="agent-driver-darwin-arm64.tar.gz"
CHECKSUM="agent-driver-darwin-arm64.tar.gz.sha256"

if [[ -n "$LOCAL_ARCHIVE" ]]; then
  if [[ ! -f "$LOCAL_ARCHIVE" ]]; then
    echo "ERROR: Archive not found: $LOCAL_ARCHIVE" >&2
    exit 1
  fi
  install_tarball "$LOCAL_ARCHIVE" "${LOCAL_ARCHIVE}.sha256"
elif [[ -n "$SCRIPT_DIR" && -d "$SCRIPT_DIR/AgentDriver.app" ]]; then
  install_bundle_dir "$SCRIPT_DIR/AgentDriver.app" "$SCRIPT_DIR/driver.version"
else
  if [[ "$VERSION" == "latest" ]]; then
    DOWNLOAD_BASE="https://github.com/${REPO}/releases/latest/download"
  else
    DOWNLOAD_BASE="https://github.com/${REPO}/releases/download/${VERSION}"
  fi

  if curl -fsSL --proto '=https' --tlsv1.2 "${DOWNLOAD_BASE}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}" \
     && curl -fsSL --proto '=https' --tlsv1.2 "${DOWNLOAD_BASE}/${CHECKSUM}" -o "${TMP_DIR}/${CHECKSUM}"; then
    install_tarball "${TMP_DIR}/${ARCHIVE}" "${TMP_DIR}/${CHECKSUM}"
  elif [[ -n "$REPO_ROOT" && -f "$REPO_ROOT/Package.swift" && -x "$REPO_ROOT/scripts/build-macos.sh" ]]; then
    echo "[install] no prebuilt release for ${REPO} (${VERSION}); building locally"
    AGENT_DRIVER_APP_DIR="$APP_DIR" AGENT_DRIVER_BIN_DIR="$BIN_DIR" "$REPO_ROOT/scripts/build-macos.sh"
  else
    echo "ERROR: Prebuilt release unavailable for ${REPO} (${VERSION})." >&2
    echo "Download the CI artifact from https://github.com/${REPO}/actions or build from source:" >&2
    echo "  git clone https://github.com/${REPO}.git && cd agent-driver && ./scripts/build-macos.sh" >&2
    exit 1
  fi
fi

SHELL_RC="$HOME/.zshrc"
[[ "${SHELL:-}" == *"bash" ]] && SHELL_RC="$HOME/.bash_profile"

if [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
  if [[ "$ADD_PATH" -eq 1 ]]; then
    if ! grep -Fq "$BIN_DIR" "$SHELL_RC" 2>/dev/null; then
      printf '\nexport PATH="%s:$PATH"\n' "$BIN_DIR" >> "$SHELL_RC"
    fi
    echo "[path] updated $SHELL_RC (run: source \"$SHELL_RC\")"
  else
    echo "[path] export PATH=\"$BIN_DIR:\$PATH\""
  fi
fi

echo "[ok] app=$APP_DIR"
echo "[ok] bin=$BIN_DIR/agent-driver"

if [[ "$RUN_GRANT" -eq 1 ]]; then
  if [[ "$WITH_VISION" -eq 1 ]]; then
    "$BIN_DIR/agent-driver" grant --with-vision
  else
    "$BIN_DIR/agent-driver" grant
  fi
else
  echo "[next] $BIN_DIR/agent-driver grant"
  echo "[next] $BIN_DIR/agent-driver doctor"
fi
