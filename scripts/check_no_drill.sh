#!/bin/bash
# 检查正式版二进制里没有调试用的开关：「测速时退出」自检（QuitDrill）、动画放慢（PanelMotion）。
# 用法：scripts/check_no_drill.sh <二进制文件>
# 退出码：0 没有；1 有（拒绝打包）；2 没能检查（也拒绝）。
# 直接让 grep 读文件，不要写成 strings | grep -q：grep -q 一找到就退出，strings 随即因 SIGPIPE 失败，
# 在 pipefail 下整条管道算失败，「找到了」反而被当成「没找到」，检查形同虚设。
set -uo pipefail
BIN="${1:?用法：scripts/check_no_drill.sh <二进制文件>}"
status=0
grep -q -a -F -e MACPULSE_QUIT_DRILL -e MACPULSE_SLOW_MOTION -- "$BIN" || status=$?
case "$status" in
  0) echo "拒绝继续：${BIN} 里含有调试用的开关（QuitDrill 或动画放慢）。" >&2; exit 1 ;;
  1) exit 0 ;;
  *) echo "拒绝继续：没能检查 ${BIN}（grep 退出码 ${status}）。" >&2; exit 2 ;;
esac
