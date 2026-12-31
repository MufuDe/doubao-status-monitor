#!/bin/bash
# 构建豆包状态监控菜单栏小工具（无需 Xcode 工程，只需命令行工具）
set -euo pipefail

cd "$(dirname "$0")"
APP_NAME="豆包状态监控"
BUNDLE_ID="com.local.doubaostatus"
DIST="dist"
APP="$DIST/$APP_NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "→ 生成图标…"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s assets/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s*2)); sips -z $d $d assets/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cp assets/tip-alipay.jpg assets/tip-wechat.jpg "$APP/Contents/Resources/"
rm -rf "$(dirname "$ICONSET")"

echo "→ 编译 Swift 源码…"
swiftc -O -framework Cocoa -framework UserNotifications \
  -o "$APP/Contents/MacOS/DoubaoStatusMonitor" \
  src/DoubaoStatusMonitor.swift

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>DoubaoStatusMonitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.5.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
</dict>
</plist>
PLIST

echo "→ 临时签名（ad-hoc）…"
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "✅ 构建完成：$APP"
