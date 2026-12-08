#!/system/bin/sh
# ============================================================
# v35 probes/probe_temp.sh —— 温度探头
# ============================================================
# 输出到 $WORK/temp.txt
#
# 只认 "Current temperatures from HAL" 那一段。
# 上面还有个 "Cached temperatures"，那是系统缓存的旧值，
# 手机刚唤醒时可能还是几分钟前的数，拿它判断会误报。
#
# 字段顺序在真机上不固定：见过 mValue 在前，也见过 mName 在前。
# 所以不能写死顺序 —— 先按 mName 定位到那一行，再从行里抠 mValue。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"
. "$LIB/auth.sh"

auth_submit temp || { echo "ERR=token" >&2; exit 2; }

_now=$(date +%s 2>/dev/null)
_raw=$(dumpsys thermalservice 2>/dev/null \
  | sed -n '/Current temperatures from HAL/,/Current cooling/p')

if [ -z "$_raw" ]; then
  { echo "OK=0"; echo "REASON=no_hal"; echo "STAMP=$_now"; } | write_state "$WORK/temp.txt"
  exit 1
fi

_tval() {
  printf '%s\n' "$_raw" | grep "mName=$1," \
    | sed -n 's/.*mValue=\([0-9][0-9.]*\).*/\1/p' | head -1 | cut -c1-6
}

_cpu=$(_tval CPU)
_gpu=$(_tval GPU)
_bat=$(_tval BATTERY)
_skin=$(_tval SKIN)
_pa=$(_tval POWER_AMPLIFIER)
_npu=$(_tval NPU)

if [ -z "$_cpu$_gpu$_bat$_skin" ]; then
  { echo "OK=0"; echo "REASON=no_sensor"; echo "STAMP=$_now"; } | write_state "$WORK/temp.txt"
  exit 1
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "CPU=$_cpu"
  echo "GPU=$_gpu"
  echo "BAT=$_bat"
  echo "SKIN=$_skin"
  echo "PA=$_pa"
  echo "NPU=$_npu"
} | write_state "$WORK/temp.txt"

# 顺手给 Scene 写一份，格式跟原来的 scene_temp_writer 一致
{
  echo "CPU=${_cpu:--}"
  echo "GPU=${_gpu:--}"
  echo "BATTERY=${_bat:--}"
  echo "SKIN=${_skin:--}"
  echo "PA=${_pa:--}"
  echo "NPU=${_npu:--}"
} > "$WORK/scene.t" 2>/dev/null && mv -f "$WORK/scene.t" /sdcard/Download/scene_temps.conf 2>/dev/null
