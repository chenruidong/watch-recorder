#!/bin/bash
# Run WatchRecorder XCTest suites on an available iPhone Simulator and macOS.
set -euo pipefail

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/app.env"

SIM_ID="${SIM_ID:-$(xcrun simctl list devices available | grep -E "iPhone " | grep -Eo '[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}' | head -n 1 || true)}"
if [ -z "$SIM_ID" ]; then
  echo "No available iPhone Simulator found."
  exit 1
fi

mkdir -p "$ROOT/build"
log="$ROOT/build/test.log"
echo "testing ${SCHEME} on Simulator ${SIM_ID}…"
if ! xcodebuild -project "$ROOT/$PROJECT" -scheme "$SCHEME" \
     -destination "platform=iOS Simulator,id=$SIM_ID" \
     -derivedDataPath "$ROOT/build/dd-sim" \
     CODE_SIGNING_ALLOWED=NO test > "$log" 2>&1; then
  grep -E "error:|failed|Test Case" "$log" | tail -30
  echo "iOS tests failed (full log: $log)"
  exit 1
fi
grep -E "Executed" "$log" | tail -1

mac_log="$ROOT/build/test-mac.log"
echo "testing ${MAC_SCHEME} on macOS…"
if ! xcodebuild -project "$ROOT/$PROJECT" -scheme "$MAC_SCHEME" \
     -destination "platform=macOS" \
     -derivedDataPath "$ROOT/build/dd-mac-test" \
     CODE_SIGN_IDENTITY="-" CODE_SIGN_ENTITLEMENTS="" CODE_SIGNING_REQUIRED=NO test > "$mac_log" 2>&1; then
  grep -E "error:|failed|Test Case" "$mac_log" | tail -30
  echo "macOS tests failed (full log: $mac_log)"
  exit 1
fi
grep -E "Executed" "$mac_log" | tail -1
