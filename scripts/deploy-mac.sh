#!/bin/bash
# Build WatchRecorderMac, install to /Applications/WatchRecorder.app, and launch.
#   ./scripts/deploy-mac.sh [--no-build]
set -euo pipefail

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FLAG="${1:-}"

CALLER_PREFIX="${BUNDLE_ID_PREFIX:-}"
CALLER_KEY_ID="${ASC_KEY_ID:-}"
CALLER_ISSUER_ID="${ASC_ISSUER_ID:-}"
CALLER_KEY_PATH="${ASC_KEY_PATH:-}"

[ -f "$HOME/.appstoreconnect/config.env" ] && source "$HOME/.appstoreconnect/config.env"
[ -f "$ROOT/.env.local" ] && source "$ROOT/.env.local"
# shellcheck disable=SC1091
source "$ROOT/app.env"

[ -n "$CALLER_PREFIX" ] && BUNDLE_ID_PREFIX="$CALLER_PREFIX"
[ -n "$CALLER_KEY_ID" ] && ASC_KEY_ID="$CALLER_KEY_ID"
[ -n "$CALLER_ISSUER_ID" ] && ASC_ISSUER_ID="$CALLER_ISSUER_ID"
[ -n "$CALLER_KEY_PATH" ] && ASC_KEY_PATH="$CALLER_KEY_PATH"

XCODEBUILD_AUTH_ARGS=()
if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
  ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
  ASC_KEY_PATH="${ASC_KEY_PATH/#\~/$HOME}"
  if [ -f "$ASC_KEY_PATH" ]; then
    XCODEBUILD_AUTH_ARGS=(
      -authenticationKeyPath "$ASC_KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
  fi
fi

if [ -z "${BUNDLE_ID_PREFIX:-}" ] && [ -f "$ROOT/local.xcconfig" ]; then
  BUNDLE_ID_PREFIX="$(awk -F= '/^[[:space:]]*BUNDLE_ID_PREFIX[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$ROOT/local.xcconfig")"
fi
BUNDLE_ID_PREFIX="${BUNDLE_ID_PREFIX:-com.example}"
BUNDLE="${BUNDLE_ID_PREFIX}.${BUNDLE_SUFFIX}"

APP_NAME="${SCHEME}.app"
BUILT_APP="$ROOT/build/dd-mac/Build/Products/Release/${APP_NAME}"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
DEST_APP="${INSTALL_DIR}/${APP_NAME}"
LOG="$ROOT/build/deploy-mac.log"
mkdir -p "$ROOT/build"

if [ "$FLAG" != "--no-build" ]; then
  echo "building ${MAC_SCHEME} (${BUNDLE}) for macOS…"
  if ! xcodebuild -project "$ROOT/$PROJECT" -scheme "$MAC_SCHEME" -configuration Release \
       -destination 'platform=macOS' -derivedDataPath "$ROOT/build/dd-mac" \
       ${XCODEBUILD_AUTH_ARGS[@]+"${XCODEBUILD_AUTH_ARGS[@]}"} \
       -allowProvisioningUpdates build > "$LOG" 2>&1; then
    grep -E "error:" "$LOG" | head -20
    echo "build failed (full log: $LOG)"
    exit 1
  fi
fi

osascript -e "tell application id \"$BUNDLE\" to quit" >/dev/null 2>&1 || true
for _ in $(seq 1 25); do
  if ! pgrep -f "${DEST_APP}/Contents/MacOS/" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done
if pgrep -f "${DEST_APP}/Contents/MacOS/" >/dev/null 2>&1; then
  pkill -f "${DEST_APP}/Contents/MacOS/" >/dev/null 2>&1 || true
  sleep 0.5
fi

echo "installing ${APP_NAME} to ${DEST_APP}…"
mkdir -p "$INSTALL_DIR"
rm -rf "$DEST_APP"
ditto "$BUILT_APP" "$DEST_APP"
echo "installed: $DEST_APP"

if [ "${NO_LAUNCH:-0}" != "1" ]; then
  open "$DEST_APP"
  echo "launched"
fi
