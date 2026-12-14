#!/bin/bash
# 编译并拼装 build/MacPulse.app（只需要 Command Line Tools）。
# 用法：scripts/build_app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product MacPulse
BIN="$(swift build -c release --show-bin-path)/MacPulse"

if [ ! -f Resources/AppIcon.icns ]; then
  swift scripts/make_icon.swift "$PWD" >/dev/null
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
fi

APP=build/MacPulse.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
cp "$BIN" "$APP/Contents/MacOS/MacPulse"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# 空的语言目录让系统菜单（编辑、窗口…）能按所选语言显示
: > "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
: > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>MacPulse</string>
  <key>CFBundleIdentifier</key><string>com.macpulse.app</string>
  <key>CFBundleName</key><string>MacPulse</string>
  <key>CFBundleDisplayName</key><string>MacPulse</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Personal use.</string>
</dict>
</plist>
PLIST

codesign --force --sign - --timestamp=none "$APP"
echo "$PWD/$APP"
