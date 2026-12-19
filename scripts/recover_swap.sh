#!/bin/bash
# build_app.sh 上一次在「换上新的应用包和 dSYM」的那一瞬间被打断时，把两样恢复成配对的一套：
# 两样一起放回旧的，或者都不动；最后核对应用包里的界面程序和 dSYM 的 UUID 一样，对不上的 dSYM 删掉
# （对不上的符号表会把崩溃报告对到错的函数名上，没有反而好）。
# 在已经核对过的 build 目录里运行（build_app.sh 先 cd -P 进去再调用），只用相对路径。
#
# 换的顺序（build_app.sh）：MacPulse.app → .old，MacPulse.app.dSYM → .dSYM.old，.new → MacPulse.app，
# .dSYM.new → MacPulse.app.dSYM，最后删掉两个 .old。所以：
#   - 有 MacPulse.app.old：旧的应用包已经挪开、还没换完。整套放回旧的：有 .dSYM.old 就连 dSYM 一起放回
#     （已经放进来的新 dSYM 删掉）；没有 .dSYM.old 时旧 dSYM 还在原处（或原本就没有）。已经放进来的新应用包删掉。
#   - 只有 MacPulse.app.dSYM.old：应用包在的话是已经换完、只差删 .old（它是旧的，删掉）；
#     应用包不在（原本就没有应用包）时把 dSYM 放回，交给最后的 UUID 核对。
set -euo pipefail

APP=MacPulse.app
OLD=MacPulse.app.old
DSYM=MacPulse.app.dSYM
DSYM_OLD=MacPulse.app.dSYM.old

for path in "$APP" "$OLD" "$DSYM" "$DSYM_OLD"; do
  if [ -L "$path" ]; then
    echo "拒绝继续：build/$path 是符号链接。" >&2
    exit 1
  fi
done

app_ok() { [ -d "./$APP" ] && codesign --verify --strict "./$APP" >/dev/null 2>&1; }

if [ -d "./$OLD" ] && app_ok; then
  # 新的应用包已经完整放好、签名核对通过：只是最后删 .old 时被打断。留着新的，旧的两样删掉
  # （删到一半的 .old 绝不能盖回去）；新 dSYM 没放好的话，下面的 UUID 核对会把对不上的删掉
  rm -rf "./$OLD" "./$DSYM_OLD"
elif [ -d "./$OLD" ]; then
  if [ -e "./$DSYM_OLD" ]; then
    rm -rf "./$DSYM"
    mv "./$DSYM_OLD" "./$DSYM"
  fi
  rm -rf "./$APP"
  mv "./$OLD" "./$APP"
  echo "上一次打包换到一半被打断：已把之前的应用包和 dSYM 放回。" >&2
elif [ -e "./$DSYM_OLD" ]; then
  if [ -e "./$APP" ]; then
    rm -rf "./$DSYM_OLD"
  else
    rm -rf "./$DSYM"
    mv "./$DSYM_OLD" "./$DSYM"
  fi
fi

# 两样都在时 UUID 必须一样
# 读不出来（文件坏了）当作对不上：下面会删掉那份 dSYM，不让 set -e 在这里把整个打包停掉
# 只认 dwarfdump 整个成功时的输出：坏了一部分的文件可能先打出几行 UUID 再失败
uuids() {
  local out
  if out="$(dwarfdump --uuid "$@" 2>/dev/null)"; then printf '%s\n' "$out" | awk '{print $2}' | sort | tr '\n' ' '; fi
}
if [ -d "./$DSYM" ]; then
  APP_UUID=""
  if [ -f "./$APP/Contents/MacOS/MacPulseUI" ]; then APP_UUID="$(uuids "./$APP/Contents/MacOS/MacPulseUI")"; fi
  DSYM_UUID=""
  shopt -s nullglob
  DWARF=("./$DSYM"/Contents/Resources/DWARF/*)
  shopt -u nullglob
  if [ "${#DWARF[@]}" -gt 0 ]; then DSYM_UUID="$(uuids "${DWARF[@]}")"; fi
  if [ -z "$APP_UUID" ] || [ "$APP_UUID" != "$DSYM_UUID" ]; then
    rm -rf "./$DSYM"
    echo "build/$DSYM 和应用包对不上（${APP_UUID:-没有应用包} / ${DSYM_UUID:-空}），已删掉。" >&2
  fi
fi
