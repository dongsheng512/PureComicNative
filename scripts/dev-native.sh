#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BUILD_ONLY=false
if [[ "${1:-}" == "--build-only" ]]; then
  BUILD_ONLY=true
fi

VERSION="$(awk -F'"' '/^\[workspace\.package\]/{f=1} f && /^version =/{print $2; exit}' "$ROOT/Cargo.toml")"
VERSION="${VERSION:-0.5.0}"

echo "==> [1/3] Building purecomic-daemon (Rust)..."
cargo build -p comic-daemon

echo "==> [2/3] Building PureComic (SwiftPM)..."
swift build --package-path apps/macos
SDK_VER="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo 27.0)"

APP_DIR="$ROOT/apps/macos/.build/PureComic Dev.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

echo "==> [3/3] Assembling $APP_DIR (SDK $SDK_VER)..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$ROOT/apps/macos/.build/debug/PureComic" "$MACOS_DIR/PureComic"
xcrun vtool -set-build-version macos 14.0 "$SDK_VER" -replace -output "$MACOS_DIR/PureComic" "$MACOS_DIR/PureComic"
cp "$ROOT/target/debug/purecomic-daemon" "$MACOS_DIR/purecomic-daemon"
for bundle in "$ROOT/apps/macos/.build/debug"/*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$RES_DIR/"
  fi
done
ln -sfn "$ROOT/third_party" "$RES_DIR/third_party"
if [[ -f "$ROOT/apps/macos/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/apps/macos/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
fi

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>PureComic</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>app.comic.enhance.dev</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PureComic Dev</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}-native</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>DTSDKName</key>
    <string>macosx${SDK_VER}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Comic Archive / Ebook</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>cbz</string>
                <string>cbr</string>
                <string>cb7</string>
                <string>zip</string>
                <string>rar</string>
                <string>7z</string>
                <string>epub</string>
                <string>mobi</string>
                <string>azw</string>
                <string>azw3</string>
                <string>pdf</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

codesign --force --sign - "$MACOS_DIR/PureComic"

echo "==> Assembled: $APP_DIR"
if [[ "$BUILD_ONLY" == "true" ]]; then
  exit 0
fi

echo "==> Launching PureComic.app..."
open "$APP_DIR"
