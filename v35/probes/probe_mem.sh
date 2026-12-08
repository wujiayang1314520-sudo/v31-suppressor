#!/system/bin/sh
# ============================================================
# v35 probes/probe_mem.sh —— 内存探头
# ============================================================
# 输出到 $WORK/mem.txt
#
# 算法说明：
#   内存占用 = (MemTotal - MemAvailable) / MemTotal
#   用 MemAvailable 不用 MemFree —— MemFree 只算完全空闲的页，
#   Linux 会把空闲内存拿去做缓存，导致 MemFree 常年很低、
#   看着像内存爆了。MemAvailable 是内核估算的"真能拿来用的量"。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"
. "$LIB/auth.sh"

OUT=$WORK/mem.txt
module=auth_submit

# 先交令牌
auth_submit mem || { echo "ERR=token" >&2; exit 2; }

_now=$(date +%s 2>/dev/null)
_mi=$(cat /proc/meminfo 2>/dev/null)

if [ -z "$_mi" ]; then
  { echo "OK=0"; echo "REASON=no_meminfo"; echo "STAMP=$_now"; } | write_state "$OUT"
  exit 1
fi

_total=$(printf '%s\n' "$_mi" | awk '/^MemTotal:/ {print $2}')
_avail=$(printf '%s\n' "$_mi" | awk '/^MemAvailable:/ {print $2}')
_stotal=$(printf '%s\n' "$_mi" | awk '/^SwapTotal:/ {print $2}')
_sfree=$(printf '%s\n' "$_mi" | awk '/^SwapFree:/ {print $2}')

case "$_total$_avail" in
  ''|*[!0-9]*)
    { echo "OK=0"; echo "REASON=parse"; echo "STAMP=$_now"; } | write_state "$OUT"
    exit 1 ;;
esac

[ "$_total" -gt 0 ] 2>/dev/null || {
  { echo "OK=0"; echo "REASON=total_zero"; echo "STAMP=$_now"; } | write_state "$OUT"
  exit 1
}

_mem=$(( (_total - _avail) * 100 / _total ))

_swap=-1
case "$_stotal" in
  ''|*[!0-9]*) : ;;
  *) [ "$_stotal" -gt 0 ] 2>/dev/null && _swap=$(( (_stotal - _sfree) * 100 / _stotal )) ;;
esac

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "MEM=$_mem"
  echo "SWAP=$_swap"
  echo "TOTAL=$_total"
  echo "AVAIL=$_avail"
} | write_state "$OUT"
