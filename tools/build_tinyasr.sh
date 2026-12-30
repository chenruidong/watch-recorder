#!/bin/bash
# Build native TinyASR.xcframework (iOS device arm64 + iOS Simulator arm64) from
# https://github.com/dkaraush/tinyasr and download the compact EN/ZH/VAD/LID/PAR models
# into Vendor/tinyasr/ (gitignored).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/Vendor/tinyasr"
SRC_DIR="$VENDOR/src-tinyasr"
MODELS_DIR="$VENDOR/Models"
XCFRAMEWORK="$VENDOR/TinyASR.xcframework"

export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v rustup >/dev/null 2>&1; then
  echo "Installing user-local rustup into ~/.rustup and ~/.cargo..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal
fi

rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios

mkdir -p "$VENDOR" "$MODELS_DIR"

if [ ! -d "$SRC_DIR/.git" ]; then
  echo "Cloning dkaraush/tinyasr (code & headers only, skipping 2GB models/)..."
  git clone --depth 1 --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git "$SRC_DIR"
  git -C "$SRC_DIR" sparse-checkout init --cone
  git -C "$SRC_DIR" sparse-checkout set src include
  git -C "$SRC_DIR" checkout
fi

echo "Building libtinyasr.a for iOS device (arm64) and iOS Simulator (arm64 + x86_64)..."
(
  cd "$SRC_DIR"
  IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --features c-api --target aarch64-apple-ios
  IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --features c-api --target aarch64-apple-ios-sim
  IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --features c-api --target x86_64-apple-ios
)

SIM_FAT_DIR="$VENDOR/sim-fat"
mkdir -p "$SIM_FAT_DIR"
lipo -create \
  "$SRC_DIR/target/aarch64-apple-ios-sim/release/libtinyasr.a" \
  "$SRC_DIR/target/x86_64-apple-ios/release/libtinyasr.a" \
  -output "$SIM_FAT_DIR/libtinyasr.a"

HEADERS_DIR="$VENDOR/headers"
rm -rf "$HEADERS_DIR" "$XCFRAMEWORK"
mkdir -p "$HEADERS_DIR"
cp "$SRC_DIR/include/tinyasr.h" "$SRC_DIR/include/tinylid.h" "$HEADERS_DIR/"
cat > "$HEADERS_DIR/module.modulemap" <<'EOF'
module TinyASR {
    header "tinyasr.h"
    header "tinylid.h"
    export *
}
EOF

xcodebuild -create-xcframework \
  -library "$SRC_DIR/target/aarch64-apple-ios/release/libtinyasr.a" -headers "$HEADERS_DIR" \
  -library "$SIM_FAT_DIR/libtinyasr.a" -headers "$HEADERS_DIR" \
  -output "$XCFRAMEWORK"

# Download (or copy from cache) the 5 compact gzipped models (~74 MiB total).
SCRATCH_MODELS="${SCRATCH_MODELS:-}"
for f in en-ru-uk.tzf.gz zh.tzf.gz silero_vad.onnx.gz tinylid.bin.gz tinypar.tpar.gz; do
  if [ -f "$MODELS_DIR/$f" ] && [ -s "$MODELS_DIR/$f" ]; then
    continue
  fi
  if [ -n "$SCRATCH_MODELS" ] && [ -f "$SCRATCH_MODELS/$f" ] && [ -s "$SCRATCH_MODELS/$f" ]; then
    cp "$SCRATCH_MODELS/$f" "$MODELS_DIR/$f"
  else
    echo "Downloading models/$f..."
    curl -fsSL "https://raw.githubusercontent.com/dkaraush/tinyasr/HEAD/models/$f" -o "$MODELS_DIR/$f"
  fi
done

ls -lh "$XCFRAMEWORK" "$MODELS_DIR"
echo "Done: $XCFRAMEWORK"
