#!/usr/bin/env bash
# Build a Release native macOS PureComic.app + .dmg (with 3 Golden Core ML models).
# Usage: ./scripts/package-macos-native.sh [--app-only]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_ONLY=false
if [[ "${1:-}" == "--app-only" ]]; then
  APP_ONLY=true
fi

VERSION="$(awk -F'"' '/^\[workspace\.package\]/{f=1} f && /^version =/{print $2; exit}' "$ROOT/Cargo.toml")"
VERSION="${VERSION:-0.5.0}"
ARCH="$(uname -m)"
TP="$ROOT/third_party"

echo "==> [1/6] Verifying Golden 4 Core ML models in $TP..."
for model_dir in apisr-coreml mangajanai-coreml span-coreml realcugan-coreml; do
  if [[ ! -d "$TP/$model_dir" ]] || ! find "$TP/$model_dir" -mindepth 1 -maxdepth 1 \( -name '*.mlmodelc' -o -name '*.mlpackage' \) | grep -q .; then
    echo "缺少 Core ML 模型: $TP/$model_dir" >&2
    if [[ "$model_dir" == "realcugan-coreml" ]]; then
      echo "请先运行 ./scripts/fetch-realcugan-coreml.sh" >&2
    else
      target="${model_dir%-coreml}"
      echo "请先运行 ./scripts/fetch-nextgen-coreml.sh $target" >&2
    fi
    exit 1
  fi
done

echo "==> [2/6] Building purecomic-daemon (Release)..."
cargo build --release -p comic-daemon

echo "==> [3/6] Building PureComic (SwiftPM Release)..."
swift build -c release --package-path apps/macos
SWIFT_BIN_DIR="$(swift build -c release --package-path apps/macos --show-bin-path)"
SDK_VER="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo 27.0)"

DIST_DIR="$ROOT/dist-native"
APP_DIR="$DIST_DIR/PureComic.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"
RES_TP="$RES_DIR/third_party"

echo "==> [4/6] Assembling $APP_DIR (SDK $SDK_VER)..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_TP"

cp "$SWIFT_BIN_DIR/PureComic" "$MACOS_DIR/PureComic"
xcrun vtool -set-build-version macos 14.0 "$SDK_VER" -replace -output "$MACOS_DIR/PureComic" "$MACOS_DIR/PureComic"
cp "$ROOT/target/release/purecomic-daemon" "$MACOS_DIR/purecomic-daemon"
chmod +x "$MACOS_DIR/PureComic" "$MACOS_DIR/purecomic-daemon"
for bundle in "$SWIFT_BIN_DIR"/*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$RES_DIR/"
  fi
done

if [[ -f "$ROOT/apps/macos/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/apps/macos/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
fi

if [[ -f "$TP/NOTICE" ]]; then
  cp "$TP/NOTICE" "$RES_TP/NOTICE"
fi

# Pack only .mlmodelc (fallback to .mlpackage if uncompiled) for Golden 4 models
for model_dir in apisr-coreml mangajanai-coreml span-coreml realcugan-coreml; do
  src_dir="$TP/$model_dir"
  copied=()
  while IFS= read -r -d '' entry; do
    name="$(basename "$entry")"
    if [[ "$name" == *.mlmodelc ]]; then
      mkdir -p "$RES_TP/$model_dir"
      cp -R "$entry" "$RES_TP/$model_dir/$name"
      copied+=("$name")
    elif [[ "$name" == *.mlpackage ]]; then
      stem="${name%.mlpackage}"
      if [[ -d "$src_dir/${stem}.mlmodelc" ]] || find "$src_dir" -mindepth 1 -maxdepth 1 -name "${stem}.*.mlmodelc" | grep -q .; then
        continue
      fi
      mkdir -p "$RES_TP/$model_dir"
      cp -R "$entry" "$RES_TP/$model_dir/$name"
      copied+=("$name")
    fi
  done < <(find "$src_dir" -mindepth 1 -maxdepth 1 \( -name '*.mlmodelc' -o -name '*.mlpackage' \) -print0 | sort -z)
  if (( ${#copied[@]} > 0 )); then
    echo "    + 黄金模型 $model_dir: ${copied[*]}"
  else
    echo "缺少可打包的 Core ML 模型文件: $src_dir" >&2
    exit 1
  fi
done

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
    <string>app.comic.enhance</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PureComic</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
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

plutil -lint "$CONTENTS_DIR/Info.plist"

echo "==> [5/6] Signing $APP_DIR (identity: ${CODESIGN_IDENTITY:--})..."
codesign --force --deep --sign "${CODESIGN_IDENTITY:--}" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

if [[ "$APP_ONLY" == "false" ]]; then
  DMG_PATH="$DIST_DIR/PureComic-${VERSION}-macos-${ARCH}.dmg"
  STAGING="$(mktemp -d)"
  trap 'rm -rf "$STAGING"' EXIT
  cp -R "$APP_DIR" "$STAGING/PureComic.app"
  ln -s /Applications "$STAGING/Applications"
  rm -f "$DMG_PATH"
  echo "==> [6/6] Creating DMG: $DMG_PATH..."
  if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from --format UDZO --volumeName "PureComic" "$STAGING" "$DMG_PATH"
  else
    hdiutil create -volname "PureComic" -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH"
  fi
fi

# Prevent duplicate Launchpad entries from build-product .app
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREG" ]]; then
  "$LSREG" -u "$APP_DIR" >/dev/null 2>&1 || true
fi

if [[ "$APP_ONLY" == "false" ]]; then
  rm -rf "$APP_DIR"
fi

echo
echo "==> Done:"
ls -lh "$DIST_DIR"
