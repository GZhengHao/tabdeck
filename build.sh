#!/bin/zsh
# 编译 TabDeck.app（Universal：Apple Silicon + Intel），只需 Xcode Command Line Tools
# 用法：./build.sh          → build/TabDeck.app
#       ./build.sh install  → 另外复制到 /Applications 并重新启动
#       ./build.sh release  → 另外打包 dist/TabDeck-<版本>.dmg 和 .zip
set -e
cd "$(dirname "$0")"

VERSION=1.0.0
BUNDLE_ID=io.github.gzhenghao.TabDeck
APP=build/TabDeck.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

ARCHS=(arm64 x86_64)
[[ "$FAST" == 1 ]] && ARCHS=($(uname -m))
BINS=()
for ARCH in $ARCHS; do
  swiftc -O -swift-version 5 -parse-as-library -target $ARCH-apple-macos14 \
    Sources/*.swift -o build/obj/TabDeck-$ARCH
  BINS+=(build/obj/TabDeck-$ARCH)
done
lipo -create $BINS -output "$APP/Contents/MacOS/TabDeck"

# 图标
if [[ ! -f build/obj/icon.png ]]; then swift scripts/make_icon.swift build/obj/icon.png >/dev/null; fi
ICONSET=build/obj/TabDeck.iconset
mkdir -p $ICONSET
for s in 16 32 128 256 512; do
  sips -z $s $s build/obj/icon.png --out $ICONSET/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) build/obj/icon.png --out $ICONSET/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $ICONSET -o "$APP/Contents/Resources/TabDeck.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TabDeck</string>
  <key>CFBundleDisplayName</key><string>TabDeck</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>TabDeck</string>
  <key>CFBundleIconFile</key><string>TabDeck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST

# 用固定的“指定要求”签名：重新编译后，系统里已授予的辅助功能 / 屏幕录制权限不会失效
codesign --force --sign - -r="designated => identifier \"$BUNDLE_ID\"" "$APP"
echo "Built $PWD/$APP"

if [[ "$1" == "install" ]]; then
  pkill -x TabDeck && sleep 0.5 || true
  rm -rf /Applications/TabDeck.app
  ditto "$APP" /Applications/TabDeck.app
  open /Applications/TabDeck.app
  echo "Installed /Applications/TabDeck.app"
fi

if [[ "$1" == "release" ]]; then
  mkdir -p dist
  rm -f dist/TabDeck-$VERSION.zip dist/TabDeck-$VERSION.dmg dist/TabDeck.zip dist/TabDeck.zip.sha256
  ditto -c -k --keepParent "$APP" "dist/TabDeck-$VERSION.zip"
  scripts/make_dmg.sh "$APP" "dist/TabDeck-$VERSION.dmg"
  # 固定文件名的 zip + 校验和：供 install.sh 使用
  cp "dist/TabDeck-$VERSION.zip" dist/TabDeck.zip
  (cd dist && shasum -a 256 TabDeck.zip > TabDeck.zip.sha256)
  shasum -a 256 dist/TabDeck-$VERSION.*
fi
