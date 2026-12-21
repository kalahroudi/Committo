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
PB=/usr/libexec/PlistBuddy
# Release metadata. COMMITTO_VERSION is CFBundleShortVersionString, COMMITTO_BUILD the monotonically rising CFBundleVersion.
[ -n "${COMMITTO_VERSION:-}" ] && "$PB" -c "Set :CFBundleShortVersionString $COMMITTO_VERSION" "$APP/Contents/Info.plist"
[ -n "${COMMITTO_BUILD:-}" ] && "$PB" -c "Set :CFBundleVersion $COMMITTO_BUILD" "$APP/Contents/Info.plist"
# Sparkle feed and public EdDSA key (SPEC §12). Left as placeholders (updates stay off) until the release owner supplies them.
[ -n "${COMMITTO_FEED_URL:-}" ] && "$PB" -c "Set :SUFeedURL $COMMITTO_FEED_URL" "$APP/Contents/Info.plist"
[ -n "${COMMITTO_SU_PUBLIC_ED_KEY:-}" ] && "$PB" -c "Set :SUPublicEDKey $COMMITTO_SU_PUBLIC_ED_KEY" "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] || swift Scripts/make-icon.swift Resources/AppIcon.icns
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sparkle.framework (SwiftPM binary artifact), found next to the build or in the package's artifacts.
SPARKLE_FW=$(find "$BIN" .build/artifacts -type d -name Sparkle.framework -path '*macos-arm64_x86_64*' 2>/dev/null | head -1 || true)
[ -z "$SPARKLE_FW" ] && SPARKLE_FW=$(find "$BIN" -type d -name Sparkle.framework 2>/dev/null | head -1 || true)
if [ -n "$SPARKLE_FW" ]; then
  mkdir -p "$APP/Contents/Frameworks"; ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"
  install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Committo" 2>/dev/null || true
else
  echo "Sparkle.framework not found: the app will not launch. Run 'swift build' once to fetch it." >&2; exit 1
fi

# --- Signing (CODESIGN_IDENTITY="Developer ID Application: Name (TEAMID)"; unset or "-" = ad hoc, fine for local runs) ---
ID="${CODESIGN_IDENTITY:--}"
if [ "$ID" = "-" ]; then
  codesign --force --deep --sign - "$APP"
else
  # Inside out, hardened runtime + timestamp (required for notarization). Sparkle's helpers first, then the framework.
  S=(codesign --force --options runtime --timestamp --sign "$ID")
  FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
  for x in "$FW/XPCServices/Installer.xpc" "$FW/XPCServices/Downloader.xpc" "$FW/Autoupdate" "$FW/Updater.app"; do [ -e "$x" ] && "${S[@]}" "$x"; done
  "${S[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
  for x in "$APP"/Contents/Resources/bin/*; do "${S[@]}" "$x"; done
  "${S[@]}" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
fi

# --- Archive, notarization and stapling (set NOTARY_PROFILE, or APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD) ---
VERSION=$("$PB" -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
ZIP="dist/Committo-$VERSION.zip"
if [ "$ID" != "-" ] && { [ -n "${NOTARY_PROFILE:-}" ] || [ -n "${APPLE_ID:-}" ]; }; then
  ditto -c -k --keepParent "$APP" dist/notarize.zip
  if [ -n "${NOTARY_PROFILE:-}" ]; then xcrun notarytool submit dist/notarize.zip --keychain-profile "$NOTARY_PROFILE" --wait
  else xcrun notarytool submit dist/notarize.zip --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait; fi
  rm -f dist/notarize.zip
  xcrun stapler staple "$APP"; xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
elif [ "$ID" != "-" ]; then echo "Signed but not notarized (set NOTARY_PROFILE or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_PASSWORD)."
fi
# The Sparkle archive is made after stapling so the ticket travels with it. Only when asked: COMMITTO_ARCHIVE=1.
if [ "${COMMITTO_ARCHIVE:-0}" = 1 ]; then
  rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"; echo "Archive $ZIP"
fi
echo "Built $APP ($VERSION)"
