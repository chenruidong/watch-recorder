#!/bin/bash
# Build WatchRecorder (iOS + embedded Apple Watch app), install to paired iPhone, and launch.
#   ./scripts/deploy.sh [--no-build]
#   DEVICE=<udid-or-uuid> ./scripts/deploy.sh
set -euo pipefail

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FLAG="${1:-}"

CALLER_DEVICE="${DEVICE:-}"
CALLER_PREFIX="${BUNDLE_ID_PREFIX:-}"
CALLER_KEY_ID="${ASC_KEY_ID:-}"
CALLER_ISSUER_ID="${ASC_ISSUER_ID:-}"
CALLER_KEY_PATH="${ASC_KEY_PATH:-}"

[ -f "$HOME/.appstoreconnect/config.env" ] && source "$HOME/.appstoreconnect/config.env"
[ -f "$ROOT/.env.local" ] && source "$ROOT/.env.local"
# shellcheck disable=SC1091
source "$ROOT/app.env"

[ -n "$CALLER_DEVICE" ] && DEVICE="$CALLER_DEVICE"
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

APP="$ROOT/build/dd/Build/Products/Release-iphoneos/${SCHEME}.app"
LOG="$ROOT/build/deploy.log"
mkdir -p "$ROOT/build"

if [ "$FLAG" != "--no-build" ]; then
  echo "building ${SCHEME} (${BUNDLE})…"
  if ! xcodebuild -project "$ROOT/$PROJECT" -scheme "$SCHEME" -configuration Release \
       -destination 'generic/platform=iOS' -derivedDataPath "$ROOT/build/dd" \
       ${XCODEBUILD_AUTH_ARGS[@]+"${XCODEBUILD_AUTH_ARGS[@]}"} \
       -allowProvisioningUpdates build > "$LOG" 2>&1; then
    grep -E "error:" "$LOG" | head -20
    echo "build failed (full log: $LOG)"
    exit 1
  fi
fi

if [ -z "${DEVICE:-}" ]; then
  DEVICE="$(xcrun devicectl list devices 2>/dev/null | grep -E " (available|connected)" | grep -i "iPhone" | grep -Eo '[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}|[0-9A-F]{8}-[0-9A-F]{16}' | head -n 1 || true)"
fi

if [ -z "${DEVICE:-}" ] || ! xcrun devicectl list devices 2>/dev/null | grep "$DEVICE" | grep -qE " (available|connected)"; then
  echo "Target iPhone (${DEVICE:-none}) isn't available. Set DEVICE=<UDID> or connect your iPhone."
  xcrun devicectl list devices 2>/dev/null || true
  exit 1
fi

install() {
  xcrun devicectl device install app --device "$DEVICE" "$APP" 2>&1 \
    | grep -E "installationURL|ERROR|error" | head -3
}

echo "installing ${SCHEME} to ${DEVICE}…"
out="$(install)"
if ! grep -q installationURL <<<"$out"; then
  echo "$out"; echo "retrying…"; sleep 2
  out="$(install)"
  grep -q installationURL <<<"$out" || { echo "$out"; exit 1; }
fi
echo "installed"

if xcrun devicectl device process launch --device "$DEVICE" --terminate-existing "$BUNDLE" > /dev/null 2>&1; then
  echo "launched"
else
  echo "installed but not launched: unlock the device and open ${SCHEME} from the Home Screen"
fi
