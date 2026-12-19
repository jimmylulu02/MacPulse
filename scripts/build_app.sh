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

# 正式版按体积优化：-Osize + 整个程序一起做链接时优化（LTO），再去掉符号表。
# 程序文件从 6.2 MB 降到约 1.7 MB，界面和功能不变。
# 遇到 LTO 相关的编译问题时，可以用 MACPULSE_LTO=0 scripts/build_app.sh 退回 swift build（同样 -Osize + 去符号，约 2.1 MB）。
if [ "${MACPULSE_LTO:-1}" = "0" ]; then
  swift build -c release --product MacPulse
  BIN="$(swift build -c release --show-bin-path)/MacPulse"
else
  OBJ=build/obj
  if [ -L "$OBJ" ]; then
    echo "拒绝继续：$OBJ 是符号链接。" >&2
    exit 1
  fi
  rm -rf "./$OBJ"
  mkdir -p "$OBJ"
  SDK="$(xcrun --show-sdk-path)"
  # 最低系统版本也从 Package.swift 读（platforms: [.macOS("26.0")]）
  MIN_OS="$(grep -o 'macOS("[0-9.]*")' Package.swift | head -1 | sed 's/.*("\(.*\)")/\1/')"
  if [ -z "$MIN_OS" ]; then
    echo "拒绝继续：没能从 Package.swift 读出最低系统版本。" >&2
    exit 1
  fi
  TARGET="$(uname -m)-apple-macos$MIN_OS"
  # 和 Package.swift 保持一致：语言模式 5、package 访问级别、SWIFT_PACKAGE；不定义 DEBUG（调试开关不会编进来）
  SWIFTFLAGS=(-sdk "$SDK" -target "$TARGET" -swift-version 5 -Osize -wmo -parse-as-library
    -package-name MacPulse -DSWIFT_PACKAGE -lto=llvm-full
    -Xfrontend -internalize-at-link
    -Xfrontend -sil-inline-caller-benefit-reduction-factor -Xfrontend 8)
  # 链接的系统框架直接从 Package.swift 读，避免两处不一致
  FRAMEWORKS=()
  for fw in $(grep -o 'linkedFramework("[A-Za-z0-9_]*")' Package.swift | sed 's/.*("\(.*\)")/\1/'); do
    FRAMEWORKS+=(-framework "$fw")
  done
  CORE_SOURCES=()
  while IFS= read -r f; do CORE_SOURCES+=("$f"); done < <(find Sources/PulseCore -name '*.swift' | sort)
  APP_SOURCES=()
  while IFS= read -r f; do APP_SOURCES+=("$f"); done < <(find Sources/MacPulse -name '*.swift' | sort)
  swiftc "${SWIFTFLAGS[@]}" -module-name PulseCore \
    -emit-module -emit-module-path "$OBJ/PulseCore.swiftmodule" \
    -c "${CORE_SOURCES[@]}" -o "$OBJ/PulseCore.o"
  swiftc "${SWIFTFLAGS[@]}" -module-name MacPulse -I "$OBJ" \
    -c "${APP_SOURCES[@]}" -o "$OBJ/MacPulse.o"
  # -no_exported_symbols：主程序不需要导出符号（-internalize-at-link 已假定整个程序在这一次链接里）
  # -machine-outliner-reruns：把重复的机器指令片段多合并几轮
  # -platform_version：程序里记的 SDK 版本和 swift build 出来的一样，等于最低系统版本（26.0）。
  #   系统框架（SwiftUI 等）按这个版本决定用新旧哪套行为，写成 27.0 时设置页文字的显示方式就变了。
  swiftc -sdk "$SDK" -target "$TARGET" -Osize -lto=llvm-full -emit-executable \
    "$OBJ/PulseCore.o" "$OBJ/MacPulse.o" \
    -no-stdlib-rpath -Xlinker -rpath -Xlinker /usr/lib/swift \
    -Xlinker -dead_strip -Xlinker -no_exported_symbols \
    -Xlinker -mllvm -Xlinker -machine-outliner-reruns=3 \
    -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_OS" -Xlinker "$MIN_OS" \
    "${FRAMEWORKS[@]}" -o "$OBJ/MacPulse"
  BIN="$ROOT/$OBJ/MacPulse"
fi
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
# 去掉符号表（只影响崩溃报告里的函数名；build/ 里留着带符号的原文件，可以用 atos 对照）
strip "$APP/Contents/MacOS/MacPulse"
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
