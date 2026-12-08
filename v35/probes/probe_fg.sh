#!/system/bin/sh
# ============================================================
# v35 probes/probe_fg.sh —— 前台探头
# ============================================================
# 单独一条,只回答"现在前台是哪个应用"。
# 通知要显示它，压制要避开它，两个地方都要用。
#
# 前台判不准的后果最严重：判错就会把正在用的应用当后台清掉。
# 所以这里三种 dumpsys 写法都试一遍，取到为止。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"
. "$LIB/auth.sh"

auth_submit fg >/dev/null 2>&1

_now=$(date +%s 2>/dev/null)
_act=$(dumpsys activity activities 2>/dev/null)

if [ -z "$_act" ]; then
  { echo "OK=0"; echo "REASON=no_activity"; echo "STAMP=$_now"; } | write_state "$WORK/foreground.txt"
  exit 1
fi

_fg=""
_fg=$(printf '%s\n' "$_act" | sed -n 's/.*mResumedActivity.*u[0-9]* \([a-zA-Z0-9_.]*\)\/.*/\1/p' | head -1)
[ -z "$_fg" ] && _fg=$(printf '%s\n' "$_act" | sed -n 's/.*ResumedActivity.*u[0-9]* \([a-zA-Z0-9_.]*\)\/.*/\1/p' | head -1)
[ -z "$_fg" ] && _fg=$(printf '%s\n' "$_act" | sed -n 's/.*mFocusedApp.*u[0-9]* \([a-zA-Z0-9_.]*\)\/.*/\1/p' | head -1)

# 可见集合：这些也不能动
_vis=$(printf '%s\n' "$_act" | awk '
  /ActivityRecord\{/ {
    p = ""
    n = split($0, a, " ")
    for (i = 1; i <= n; i++) {
      if (a[i] ~ /^[a-z][a-z0-9_]*(\.[a-z0-9_]+)+\//) { p = a[i]; sub(/\/.*/, "", p); break }
    }
    if (p == "") next
    if ($0 ~ /visible=true/) print p
  }' | sort -u | tr '\n' ',' | sed 's/,$//')

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "FG=$_fg"
  echo "VISIBLE=$_vis"
} | write_state "$WORK/foreground.txt"
