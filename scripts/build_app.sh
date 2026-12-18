#!/bin/bash
# 编译并拼装 build/MacPulse.app（只需要 Command Line Tools）。
# 用法：scripts/build_app.sh
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd -P)"

# 只在仓库自己的 build/ 里删和建：build 或里面的产物如果是符号链接（可能指到别处），直接拒绝。
for path in build build/MacPulse.app build/AppIcon.iconset Resources Resources/AppIcon.icns; do
  if [ -L "$path" ]; then
    echo "拒绝继续：$path 是符号链接，可能指向仓库外。请先移走它。" >&2
    exit 1
  fi
done
mkdir -p build
if [ "$(cd build && pwd -P)" != "$ROOT/build" ]; then
  echo "拒绝继续：build 目录不在仓库里。" >&2
  exit 1
fi

swift build -c release --product MacPulse
BIN="$(swift build -c release --show-bin-path)/MacPulse"
# 「测速时退出」自检只能出现在调试版里（含有或没能检查都会停下）
bash scripts/check_no_drill.sh "$BIN"

# 图标已经提交在仓库里；没有时才现画（直接写 Resources/AppIcon.icns，不留中间文件）
if [ ! -f Resources/AppIcon.icns ]; then
  swift scripts/make_icon.swift "$PWD" >/dev/null
fi
# 旧版本画图标时会在 build/ 里留下约 1 MB 的 AppIcon.iconset，用不到了
rm -rf build/AppIcon.iconset

ICON="$ROOT/Resources/AppIcon.icns"
# 编译要一分钟左右：先进入 build 的真实目录、核对它就是仓库里的 build，之后只用相对路径，
# 即使有人这时把 build 换成指向别处的链接，删和建也只发生在已核对过的这个目录里。
cd -P build
if [ "$(pwd -P)" != "$ROOT/build" ]; then
  echo "拒绝继续：build 目录在编译期间被改动了。" >&2
  exit 1
fi
APP=MacPulse.app
if [ -L "$APP" ]; then
  echo "拒绝继续：build/$APP 是符号链接。" >&2
  exit 1
fi
rm -rf "./$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
cp "$BIN" "$APP/Contents/MacOS/MacPulse"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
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
echo "$ROOT/build/$APP"
