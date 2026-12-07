#!/usr/bin/env bash
# Builds Committo.app (+ bundled `committo` CLI) into ./dist. Requires macOS 14+ and Xcode 15+ / Swift 5.9+.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
APP=dist/Committo.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/CommittoApp" "$APP/Contents/MacOS/Committo"
mkdir -p "$APP/Contents/Resources/bin"; cp "$BIN/committo" "$APP/Contents/Resources/bin/committo"
# Rust engine for large projects (optional: the app falls back to plain git without it).
CARGO=$(command -v cargo || ls "$HOME"/.rustup/toolchains/*/bin/cargo 2>/dev/null | head -1 || true)
if [ -n "$CARGO" ]; then
  export PATH="$(dirname "$CARGO"):$PATH"   # rustc must sit next to cargo (rustup toolchains without ~/.cargo/bin shims)
  RUSTUP=$(command -v rustup || true); [ -n "$RUSTUP" ] && "$RUSTUP" target add aarch64-apple-darwin x86_64-apple-darwin >/dev/null 2>&1 || true
  ENGINES=()
  for T in aarch64-apple-darwin x86_64-apple-darwin; do
    if "$CARGO" build --release --manifest-path engine/Cargo.toml --target "$T" >/dev/null 2>&1; then ENGINES+=("engine/target/$T/release/committo-engine"); fi
  done
  if [ ${#ENGINES[@]} -gt 0 ]; then
    lipo -create "${ENGINES[@]}" -output "$APP/Contents/Resources/bin/committo-engine"
    strip -x "$APP/Contents/Resources/bin/committo-engine"
  fi
else
  echo "cargo not found: bundling without committo-engine (large-project staging falls back to git add)"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] || swift Scripts/make-icon.swift Resources/AppIcon.icns
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --deep --sign "${CODESIGN_IDENTITY:--}" "$APP"
echo "Built $APP"
