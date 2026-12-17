#!/bin/bash
# run_device_check.sh —— 离线包真机一轮自检（启动 + 取日志 + 截图）
#
# 用法：bash 打包/run_device_check.sh [等待秒数]
#   - 重装由调用方负责（adb install 1053MB 太慢，不要每轮都装）
#   - 输出：logs/device_<时间>.log 与 logs/shot_<时间>.png
set -u
ADB=/d/MUMU/MuMuPlayer/nx_main/adb.exe
SERIAL=127.0.0.1:16384
WAIT=${1:-28}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/logs"
mkdir -p "$OUT"
STAMP=$(date +%H%M%S)

"$ADB" -s "$SERIAL" shell am force-stop com.lms.knight >/dev/null 2>&1
"$ADB" -s "$SERIAL" logcat -c
"$ADB" -s "$SERIAL" shell am start -n com.lms.knight/org.cocos2dx.lua.LuncherActvity >/dev/null 2>&1
sleep "$WAIT"

"$ADB" -s "$SERIAL" logcat -d -v brief > "$OUT/device_$STAMP.log" 2>&1
"$ADB" -s "$SERIAL" exec-out screencap -p > "$OUT/shot_$STAMP.png" 2>/dev/null

echo "== OFFLINE 轨迹 =="
grep -a "OFFLINE|" "$OUT/device_$STAMP.log" | sed 's/^.*\[LUA-print\] //' | head -40
echo "== Lua 异常 =="
grep -aE "attempt to|bad argument|nil value|stack traceback|LUA ERROR|\[string \"" "$OUT/device_$STAMP.log" \
  | grep -av "OFFLINE| traceback" | head -20
echo "== 产物 =="
echo "$OUT/device_$STAMP.log"
echo "$OUT/shot_$STAMP.png"
