#!/bin/bash
# 编译并拼装 build/MacPulse.app（只需要 Command Line Tools）。
# 用法：scripts/build_app.sh [--clean-build] [--no-compress]
#   --clean-build  打包成功后删掉 SwiftPM 的 .build（几百 MB；之后 swift test 会重新编译）。
#   --no-compress  不做 APFS 透明压缩（结果一样，只是占地多）。
# 环境变量：
#   MACPULSE_LTO=0         退回 swift build（见下）。
#   MACPULSE_KEEP_OBJ=1    保留 build/obj 里的中间文件（约 19 MB），默认打包后删掉。
#   MACPULSE_BUNDLE_ID=…   换一个 bundle id（例如 com.macpulse.smoketest.x），试运行的副本不碰正式版的设置。
# 崩溃报告对照函数名：build/MacPulse.app.dSYM 是同一次编译的符号表（UUID 相同，约 0.5 MB），
#   atos -o build/MacPulse.app.dSYM -arch arm64 -l <载入地址> <地址…>
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd -P)"

CLEAN=0; COMPRESS=1
for arg in "$@"; do
  case "$arg" in
    --clean-build) CLEAN=1 ;;
    --no-compress) COMPRESS=0 ;;
    *) echo "不认识的参数：$arg（可用 --clean-build、--no-compress）" >&2; exit 2 ;;
  esac
done

BUNDLE_ID="${MACPULSE_BUNDLE_ID:-com.macpulse.app}"
# 只接受反向域名的写法（字母、数字、点、连字符），写进 Info.plist 前先核对
if ! [[ "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
  echo "拒绝继续：MACPULSE_BUNDLE_ID 不是合法的 bundle id：$BUNDLE_ID" >&2
  exit 2
fi

# 只在仓库自己的 build/ 里删和建：build 或里面的产物如果是符号链接（可能指到别处），直接拒绝。
# --clean-build 要删 .build：它若是符号链接（可能指到别处）也拒绝
if [ "$CLEAN" = 1 ] && [ -L .build ]; then
  echo "拒绝继续：.build 是符号链接，--clean-build 不删它。" >&2
  exit 1
fi
for path in build build/MacPulse.app build/MacPulse.app.stage build/MacPulse.app.new build/MacPulse.app.old build/MacPulse.app.dSYM \
            build/MacPulse.app.dSYM.new build/MacPulse.app.dSYM.old build/obj build/MacPulseAgent build/AppIcon.iconset \
            Resources Resources/AppIcon.icns; do
  if [ -L "$path" ]; then
    echo "拒绝继续：$path 是符号链接，可能指向仓库外。请先移走它。" >&2
    exit 1
  fi
done

# 先把要从仓库里读的都读好（之后工作目录换成 build，源文件一律用绝对路径）
# 最低系统版本从 Package.swift 读（platforms: [.macOS("26.0")]）
MIN_OS="$(grep -o 'macOS("[0-9.]*")' Package.swift | head -1 | sed 's/.*("\(.*\)")/\1/')"
if [ -z "$MIN_OS" ]; then
  echo "拒绝继续：没能从 Package.swift 读出最低系统版本。" >&2
  exit 1
fi
# 链接的系统框架直接从 Package.swift 读，避免两处不一致
FRAMEWORKS=()
for fw in $(grep -o 'linkedFramework("[A-Za-z0-9_]*")' Package.swift | sed 's/.*("\(.*\)")/\1/'); do
  FRAMEWORKS+=(-framework "$fw")
done
CORE_SOURCES=()
while IFS= read -r f; do CORE_SOURCES+=("$ROOT/$f"); done < <(find Sources/PulseCore -name '*.swift' | sort)
APP_SOURCES=()
while IFS= read -r f; do APP_SOURCES+=("$ROOT/$f"); done < <(find Sources/MacPulse -name '*.swift' | sort)
# 界面进程的崩溃标记（C，见 Sources/CrashMarker；代码和 agent 共用 Agent/AgentCore.h）
CRASH_SOURCE="$ROOT/Sources/CrashMarker/CrashMarker.c"
CRASH_INCLUDE="$ROOT/Sources/CrashMarker/include"
# 图标已经提交在仓库里；没有时才现画（直接写 Resources/AppIcon.icns，不留中间文件）
if [ ! -f Resources/AppIcon.icns ]; then
  swift scripts/make_icon.swift "$ROOT" >/dev/null
fi
ICON="$ROOT/Resources/AppIcon.icns"

# 在 build/ 里删、建任何东西之前：只解析一次 build 的真实位置，进去并核对它就是仓库里的 build，
# 之后只用相对路径。编译要一分钟左右，即使有人这时把 build 换成指向别处的链接，
# 删和建也只发生在已核对过的这个目录里（当前目录跟着目录本身走，不跟着名字走）。
mkdir -p build
cd -P build
if [ "$(pwd -P)" != "$ROOT/build" ]; then
  echo "拒绝继续：build 目录不在仓库里。" >&2
  exit 1
fi
BUILD_DIR="$(pwd -P)"
for path in MacPulse.app MacPulse.app.stage MacPulse.app.new MacPulse.app.old MacPulse.app.dSYM MacPulse.app.dSYM.tmp MacPulse.app.dSYM.new \
            MacPulse.app.dSYM.old obj MacPulseAgent AppIcon.iconset; do
  if [ -L "$path" ]; then
    echo "拒绝继续：build/$path 是符号链接。" >&2
    exit 1
  fi
done
# 上一次在换新包的那一瞬间被打断（旧的已挪开、新的还没放完）：应用包和 dSYM 一起放回旧的一套，
# 再核对两样的 UUID 一样（见 scripts/recover_swap.sh；在当前这个已核对过的目录里做）
bash "$ROOT/scripts/recover_swap.sh"

# 正式版按体积优化：-Osize + 整个程序一起做链接时优化（LTO），再去掉符号表。
# 程序文件从 6.2 MB 降到约 1.7 MB，界面和功能不变。
# 遇到 LTO 相关的编译问题时，可以用 MACPULSE_LTO=0 scripts/build_app.sh 退回 swift build（同样 -Osize + 去符号，约 2.1 MB）。
OBJ=obj
# 上一次 LTO 编译留下的中间文件这次用不上（LTO 每次从头编译），先删掉
rm -rf "./$OBJ"
if [ "${MACPULSE_LTO:-1}" = "0" ]; then
  # swift build 只写仓库里的 .build，不碰 build/
  (cd "$ROOT" && swift build -c release --product MacPulse)
  BIN="$(cd "$ROOT" && swift build -c release --show-bin-path)/MacPulse"
else
  mkdir -p "./$OBJ"
  SDK="$(xcrun --show-sdk-path)"
  TARGET="$(uname -m)-apple-macos$MIN_OS"
  # 和 Package.swift 保持一致：语言模式 5、package 访问级别、SWIFT_PACKAGE；不定义 DEBUG（调试开关不会编进来）
  SWIFTFLAGS=(-sdk "$SDK" -target "$TARGET" -swift-version 5 -Osize -wmo -parse-as-library
    -package-name MacPulse -DSWIFT_PACKAGE -lto=llvm-full
    -Xfrontend -internalize-at-link
    -Xfrontend -sil-inline-caller-benefit-reduction-factor -Xfrontend 8)
  swiftc "${SWIFTFLAGS[@]}" -module-name PulseCore \
    -emit-module -emit-module-path "./$OBJ/PulseCore.swiftmodule" \
    -c "${CORE_SOURCES[@]}" -o "./$OBJ/PulseCore.o"
  clang -Os -Wall -Werror -target "$TARGET" -isysroot "$SDK" -I "$CRASH_INCLUDE" -c "$CRASH_SOURCE" -o "./$OBJ/CrashMarker.o"
  swiftc "${SWIFTFLAGS[@]}" -module-name MacPulse -I "./$OBJ" -I "$CRASH_INCLUDE" \
    -c "${APP_SOURCES[@]}" -o "./$OBJ/MacPulse.o"
  # -no_exported_symbols：主程序不需要导出符号（-internalize-at-link 已假定整个程序在这一次链接里）
  # -machine-outliner-reruns：把重复的机器指令片段多合并几轮
  # -platform_version：程序里记的 SDK 版本和 swift build 出来的一样，等于最低系统版本（26.0）。
  #   系统框架（SwiftUI 等）按这个版本决定用新旧哪套行为，写成 27.0 时设置页文字的显示方式就变了。
  swiftc -sdk "$SDK" -target "$TARGET" -Osize -lto=llvm-full -emit-executable \
    "./$OBJ/PulseCore.o" "./$OBJ/MacPulse.o" "./$OBJ/CrashMarker.o" \
    -no-stdlib-rpath -Xlinker -rpath -Xlinker /usr/lib/swift \
    -Xlinker -dead_strip -Xlinker -no_exported_symbols \
    -Xlinker -mllvm -Xlinker -machine-outliner-reruns=3 \
    -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_OS" -Xlinker "$MIN_OS" \
    "${FRAMEWORKS[@]}" -o "./$OBJ/MacPulse"
  BIN="$BUILD_DIR/$OBJ/MacPulse"
fi
# 「测速时退出」自检只能出现在调试版里（含有或没能检查都会停下）
bash "$ROOT/scripts/check_no_drill.sh" "$BIN"

# 菜单栏常驻进程（agent）：纯 Objective-C + AppKit，约 70 KB，平时只有它在跑（见 Agent/MacPulseAgent.m）。
# 它是应用包的 CFBundleExecutable（Contents/MacOS/MacPulse）；完整的 SwiftUI 界面是 Contents/MacOS/MacPulseUI，按需启动。
AGENT_BIN=./MacPulseAgent
clang -fobjc-arc -Os -Wall -Werror -mmacosx-version-min="$MIN_OS" \
  -framework AppKit -framework IOKit -Wl,-dead_strip \
  "$ROOT/Agent/MacPulseAgent.m" -o "$AGENT_BIN"
strip -x "$AGENT_BIN"

# 旧版本画图标时会在 build/ 里留下约 1 MB 的 AppIcon.iconset，用不到了
rm -rf ./AppIcon.iconset

APP=MacPulse.app
STAGE=MacPulse.app.stage
# 拼好、压缩、核对过签名的新应用包和它的 dSYM 先放在 .new 里，两样都核对过才一起换上：
# 中途哪一步失败，上一次打好的 MacPulse.app 和 dSYM 都原样留着（两份对得上）
NEW=MacPulse.app.new
OLD=MacPulse.app.old
DSYM=MacPulse.app.dSYM
DSYM_NEW=MacPulse.app.dSYM.new
DSYM_OLD=MacPulse.app.dSYM.old
# 旧版本留下的没去符号的整份程序（约 4.5 MB），现在改成更小的 dSYM
rm -rf "./$STAGE" "./$NEW" "./$OLD" "./$DSYM_NEW" "./$DSYM_OLD" "./$DSYM.tmp" ./MacPulse.symbols
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources/en.lproj" "$STAGE/Contents/Resources/zh-Hans.lproj"
cp "$AGENT_BIN" "$STAGE/Contents/MacOS/MacPulse"
rm -f "$AGENT_BIN"
cp "$BIN" "$STAGE/Contents/MacOS/MacPulseUI"
# 去掉符号表（只影响崩溃报告里的函数名）。去之前把符号表单独存成 dSYM，用 atos 对照：
# 没有 -g，dSYM 里没有行号信息，只有函数名（dsymutil 会提示 no debug symbols，属正常）；
# 它不带程序代码，比留一整份没去符号的程序小（2.7 MB 对 4.5 MB，压缩后约 0.5 MB 对 2.4 MB）。去符号不改 UUID，两份对得上。
dsymutil "$BIN" -o "$DSYM.tmp" 2> >(grep -v 'no debug symbols in executable' >&2)
if [ "$COMPRESS" = 1 ]; then
  ditto --noclone --hfsCompression "$DSYM.tmp" "$DSYM_NEW"
  rm -rf "./$DSYM.tmp"
else
  mv "$DSYM.tmp" "$DSYM_NEW"
fi
strip "$STAGE/Contents/MacOS/MacPulseUI"
# 中间文件（约 19 MB）默认不留；MACPULSE_KEEP_OBJ=1 时保留，方便排查编译问题
if [ "${MACPULSE_KEEP_OBJ:-0}" != "1" ]; then
  rm -rf "./$OBJ"
fi
cp "$ICON" "$STAGE/Contents/Resources/AppIcon.icns"
# 空的语言目录让系统菜单（编辑、窗口…）能按所选语言显示
: > "$STAGE/Contents/Resources/en.lproj/InfoPlist.strings"
: > "$STAGE/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"

cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>MacPulse</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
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
  <key>LSEnvironment</key><dict>
    <key>MallocSpaceEfficient</key><string>1</string>
    <key>MACPULSE_AGENT_SPACE</key><string>1</string>
  </dict>
  <key>NSHumanReadableCopyright</key><string>Personal use.</string>
</dict>
</plist>
PLIST

# 先签名，再用 APFS 透明压缩存放：签名会重写程序文件（写出来的是不压缩的），所以压缩放在签名之后。
# 压缩只改磁盘上怎么存，读出来的内容一字不差，签名照样有效。
# 不能直接 ditto：在 APFS 上它默认克隆文件，什么也不压缩，所以加 --noclone。
# 先签里面的界面程序（用同一个标识），再签整个应用包
codesign --force --sign - --timestamp=none --identifier "$BUNDLE_ID" "$STAGE/Contents/MacOS/MacPulseUI"
codesign --force --sign - --timestamp=none "$STAGE"
if [ "$COMPRESS" = 1 ]; then
  ditto --noclone --hfsCompression "$STAGE" "$NEW"
  rm -rf "./$STAGE"
  FLAGS_LINE="$(ls -lO "$NEW/Contents/MacOS/MacPulseUI")"
  if [[ "$FLAGS_LINE" != *compressed* ]]; then
    rm -rf "./$NEW"
    echo "拒绝继续：程序文件没有被压缩（这个磁盘可能不支持 APFS 透明压缩），可加 --no-compress。上一次打好的应用包没动。" >&2
    exit 1
  fi
else
  mv "$STAGE" "$NEW"
fi
if ! codesign --verify --strict "$NEW"; then
  rm -rf "./$NEW" "./$DSYM_NEW"
  echo "拒绝继续：新打好的应用包签名核对没通过。上一次打好的应用包没动。" >&2
  exit 1
fi
# dSYM 要和新的界面程序是同一次编译（UUID 相同），否则崩溃报告对不上函数名
UI_UUID="$(dwarfdump --uuid "$NEW/Contents/MacOS/MacPulseUI" | awk '{print $2}')"
DSYM_UUID="$(dwarfdump --uuid "$DSYM_NEW"/Contents/Resources/DWARF/* | awk '{print $2}')"
if [ -z "$UI_UUID" ] || [ "$UI_UUID" != "$DSYM_UUID" ]; then
  rm -rf "./$NEW" "./$DSYM_NEW"
  echo "拒绝继续：dSYM 和新的界面程序对不上（$UI_UUID / $DSYM_UUID）。上一次打好的应用包没动。" >&2
  exit 1
fi
# 新的两样都核对过了，才换掉旧的：先把旧的挪到一边（不删），新的放进来；哪一步失败就把旧的放回去
set +e
SWAP_OK=1; MOVED_APP=0; MOVED_DSYM=0; PLACED_APP=0; PLACED_DSYM=0
if [ -e "./$APP" ]; then mv "./$APP" "./$OLD" && MOVED_APP=1 || SWAP_OK=0; fi
if [ "$SWAP_OK" = 1 ] && [ -e "./$DSYM" ]; then mv "./$DSYM" "./$DSYM_OLD" && MOVED_DSYM=1 || SWAP_OK=0; fi
if [ "$SWAP_OK" = 1 ]; then mv "./$NEW" "./$APP" && PLACED_APP=1 || SWAP_OK=0; fi
if [ "$SWAP_OK" = 1 ]; then mv "./$DSYM_NEW" "./$DSYM" && PLACED_DSYM=1 || SWAP_OK=0; fi
if [ "$SWAP_OK" = 1 ]; then codesign --verify --strict "./$APP" || SWAP_OK=0; fi
if [ "$SWAP_OK" != 1 ]; then
  if [ "$PLACED_DSYM" = 1 ]; then rm -rf "./$DSYM"; fi
  if [ "$PLACED_APP" = 1 ]; then rm -rf "./$APP"; fi
  if [ "$MOVED_DSYM" = 1 ]; then mv "./$DSYM_OLD" "./$DSYM"; fi
  if [ "$MOVED_APP" = 1 ]; then mv "./$OLD" "./$APP"; fi
  rm -rf "./$NEW" "./$DSYM_NEW"
  echo "拒绝继续：换上新的应用包时出错，上一次打好的应用包和 dSYM 已放回原处。" >&2
  exit 1
fi
set -e
rm -rf "./$OLD" "./$DSYM_OLD"

if [ "$CLEAN" = 1 ]; then
  cd "$ROOT"
  rm -rf ./.build
fi
echo "$ROOT/build/$APP"
