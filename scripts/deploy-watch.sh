#!/bin/bash
# Build and directly install WatchRecorderWatch.app in place onto a paired Apple Watch.
#   ./scripts/deploy-watch.sh [--no-build]
#   WATCH_DEVICE=<udid> ./scripts/deploy-watch.sh
set -euo pipefail

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FLAG="${1:-}"
# shellcheck disable=SC1091
source "$ROOT/app.env"

WATCH_APP="$ROOT/build/dd/Build/Products/Release-watchos/${WATCH_SCHEME}.app"
LOG="$ROOT/build/deploy-watch.log"
mkdir -p "$ROOT/build"

if [ "$FLAG" != "--no-build" ] || [ ! -d "$WATCH_APP" ]; then
  echo "building ${WATCH_SCHEME} for watchOS…"
  if ! xcodebuild -project "$ROOT/$PROJECT" -scheme "$WATCH_SCHEME" -configuration Release \
       -destination 'generic/platform=watchOS' -derivedDataPath "$ROOT/build/dd" \
       -allowProvisioningUpdates build > "$LOG" 2>&1; then
    grep -E "error:" "$LOG" | head -20
    echo "build failed (full log: $LOG)"
    exit 1
  fi
fi

if [ -z "${WATCH_DEVICE:-}" ]; then
  WATCH_DEVICE="$(xcrun devicectl list devices 2>/dev/null | grep -E " (available|connected)" | grep -i "Watch" | grep -Eo '[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}|[0-9A-F]{8}-[0-9A-F]{16}' | head -n 1 || true)"
fi

if [ -z "${WATCH_DEVICE:-}" ]; then
  echo "No available Apple Watch found via devicectl. Set WATCH_DEVICE=<UDID> or sync via iPhone deploy."
  exit 1
fi

echo "installing ${WATCH_SCHEME} to ${WATCH_DEVICE} (in-place)…"
xcrun devicectl device install app --device "$WATCH_DEVICE" "$WATCH_APP"
