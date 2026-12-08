#!/system/bin/sh
# ============================================================
# v35 lib/common.sh —— 公共小工具
# ============================================================

WORK=${PROBE_WORK:-/data/local/tmp/probe_work}
mkdir -p "$WORK" 2>/dev/null
export PROBE_WORK=$WORK

# 执行通道：SERIAL 为空走本地，否则经 adb shell
x() {
  if [ -n "${SERIAL:-}" ]; then
    "$ADBBIN" -s "$SERIAL" shell "$@" 2>/dev/null
  else
    "$@" 2>/dev/null
  fi
}

is_num() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

# 写状态文件：临时文件 + mv，避免读到写一半的
write_state() {
  _f=$1
  cat > "$_f.t" 2>/dev/null && mv -f "$_f.t" "$_f" 2>/dev/null
}

# 读状态文件某字段
read_state() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

# 数据超过 N 秒没更新就算过期
data_stale() {
  _f=$1; _max=$2
  [ -f "$_f" ] || return 0
  _mt=$(stat -c %Y "$_f" 2>/dev/null)
  is_num "$_mt" || return 0
  _now=$(date +%s 2>/dev/null)
  is_num "$_now" || return 0
  [ $(( _now - _mt )) -gt "$_max" ]
}
