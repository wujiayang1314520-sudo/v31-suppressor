#!/system/bin/sh
# ============================================================
# v35 modules/tempscript.sh —— 温度脚本
# ============================================================
# 跟"温度探头"的区别：
#   探头   只负责读数，写 temp.txt
#   本脚本 读 temp.txt，判断"热不热、要不要让路"，写 tempscript.txt
#
# 为什么分开：
# 探头是纯采集，换传感器不用改判断逻辑；
# 判断是纯策略，调阈值不用碰采集代码。
#
# 输出：
#   HOT=0/1     是否过热
#   LEVEL       0正常 1偏热 2过热
#   WHY         原因说明
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"
. "$LIB/auth.sh"

auth_submit tempscript || { echo "ERR=token" >&2; exit 2; }

# 阈值，单位 °C
HOT_CPU=${HOT_CPU:-90}
WARM_CPU=${WARM_CPU:-80}
HOT_SKIN=${HOT_SKIN:-45}
WARM_SKIN=${WARM_SKIN:-42}
MAX_AGE=${MAX_AGE:-20}

_now=$(date +%s 2>/dev/null)
_tf=$WORK/temp.txt

# 数据不可用就报未知，不瞎判断
if data_stale "$_tf" "$MAX_AGE"; then
  {
    echo "OK=0"
    echo "STAMP=$_now"
    echo "HOT=0"
    echo "LEVEL=0"
    echo "WHY=温度数据不可用"
  } | write_state "$WORK/tempscript.txt"
  exit 0
fi

_ok=$(read_state "$_tf" OK)
[ "$_ok" = "1" ] || {
  { echo "OK=0"; echo "STAMP=$_now"; echo "HOT=0"; echo "LEVEL=0"; echo "WHY=探头报错"; } | write_state "$WORK/tempscript.txt"
  exit 0
}

_cpu=$(read_state "$_tf" CPU)
_skin=$(read_state "$_tf" SKIN)

# shell 没有浮点，放大 10 倍比整数
_c10=$(echo "${_cpu:--}" | awk '{printf "%d", $1 * 10}' 2>/dev/null)
_s10=$(echo "${_skin:--}" | awk '{printf "%d", $1 * 10}' 2>/dev/null)
case "$_c10" in ''|*[!0-9]*) _c10=0 ;; esac
case "$_s10" in ''|*[!0-9]*) _s10=0 ;; esac

_hotc=$(( HOT_CPU * 10 ))
_warmc=$(( WARM_CPU * 10 ))
_hots=$(( HOT_SKIN * 10 ))
_warms=$(( WARM_SKIN * 10 ))

HOT=0
LEVEL=0
WHY="正常"

if [ "$_c10" -ge "$_hotc" ] || [ "$_s10" -ge "$_hots" ]; then
  HOT=1; LEVEL=2
  WHY="过热 CPU ${_cpu:--}° 表面 ${_skin:--}°"
elif [ "$_c10" -ge "$_warmc" ] || [ "$_s10" -ge "$_warms" ]; then
  LEVEL=1
  WHY="偏热 CPU ${_cpu:--}° 表面 ${_skin:--}°"
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "HOT=$HOT"
  echo "LEVEL=$LEVEL"
  echo "WHY=$WHY"
} | write_state "$WORK/tempscript.txt"
