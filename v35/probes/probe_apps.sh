#!/system/bin/sh
# ============================================================
# v35 probes/probe_apps.sh —— 应用探头
# ============================================================
# 一次采齐三类信息，落到三个文件：
#   apps.txt    运行中的应用 + 待机桶
#   audio.txt   音频焦点 + 正在放音
#   sleep.txt   休眠应用（有包但没进程）
#
# 为什么合在一个探头：
# 三者都要用同一份进程表和 uid 表，分开采等于重复拉
# 同样的 ps / pm 好几次，手机上这是纯浪费。
#
# 待机桶含义：
#   5 豁免  10 正在用  20 常用  30 偶尔  40 很少  45 受限
#   压制就是把应用从高档推到 40/45。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"


_now=$(date +%s 2>/dev/null)

# ---------- 进程表 ----------
_ps=$(ps -A -o UID,STAT,NAME 2>/dev/null)
if [ -z "$_ps" ]; then
  { echo "OK=0"; echo "REASON=no_ps"; echo "STAMP=$_now"; } | write_state "$WORK/apps.txt"
  exit 1
fi

# ---------- 包名表 ----------
_pkgs=$(pm list packages -U 2>/dev/null | awk '
  /^package:/ {
    l = $0; sub(/^package:/, "", l)
    p = l; sub(/ .*$/, "", p)
    u = l; sub(/^.*uid:/, "", u); sub(/,.*$/, "", u); sub(/[^0-9].*$/, "", u)
    if (p != "" && u != "") print u, p
  }')
if [ -z "$_pkgs" ]; then
  { echo "OK=0"; echo "REASON=no_pkgs"; echo "STAMP=$_now"; } | write_state "$WORK/apps.txt"
  exit 1
fi

# 存一份 uid 表给别处用
printf '%s\n' "$_pkgs" > "$WORK/uidmap" 2>/dev/null

# 建"uid → 包名"的反查表，用一次 awk 做完。
#
# 原来每个 uid 都要跑一次 awk 遍历整张包表（466 行），
# 十几个应用就是十几次全表扫描。5 秒一次地跑，
# 纯属把 CPU 烧在重复劳动上。
# 现在一次 awk 直接输出 "uid pkg"，后面全部 grep 查表。
awk '$1 != "" && $2 != "" { print $1, $2 }' "$WORK/uidmap" > "$WORK/uid2pkg" 2>/dev/null

# ---------- 运行中的应用 ----------
# 只取 uid >= 10000 的用户应用，系统件另算
_running_uid=$(printf '%s\n' "$_ps" | awk '
  NF >= 3 && $1 ~ /^[0-9]+$/ && $1 >= 10000 { print $1 }' | sort -u)

_apk=""
_n=0
for _u in $_running_uid; do
  _pn=$(grep "^$_u " "$WORK/uid2pkg" 2>/dev/null | head -1 | awk '{print $2}')
  [ -z "$_pn" ] && continue
  # 系统组件和键盘输入法不进压制名单
  case "$_pn" in
    com.android.*|android|android.*) continue ;;
    com.vivo.*|com.bbk.*|com.iqoo.*) continue ;;
    com.mediatek.*|com.qualcomm.*|vendor.*) continue ;;
    com.google.android.gms|com.google.android.gsf) continue ;;
  esac
  _apk="$_apk$_pn,"
  _n=$((_n + 1))
done
_apk=$(echo "$_apk" | sed 's/,$//')

# ---------- 待机桶 ----------
# 只查真在跑的应用，不遍历全表（那要几百次远程命令）。
#
# 上限 60：原来卡 25，导致第 26 个开外的应用进不了 BUCKETS，
# press 只认 BUCKETS 里的 30-44 段，于是那些应用内存爆了也永远压不到 ——
# 候选集被这一头卡死。60 足够覆盖常见后台规模，
# 100 上限留给显式扩展：APPS_BUCKET_MAX。
_bk=""
_bn=0
_BKMAX=${APPS_BUCKET_MAX:-60}
for _pn in $(echo "$_apk" | tr ',' ' '); do
  [ "$_bn" -ge "$_BKMAX" ] && break
  _b=$(cmd activity get-standby-bucket "$_pn" 2>/dev/null | head -1 | tr -d ' \r')
  is_num "$_b" || continue
  _bk="$_bk$_pn:$_b,"
  _bn=$((_bn + 1))
done
_bk=$(echo "$_bk" | sed 's/,$//')

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "COUNT=$_n"
  echo "APPS=$_apk"
  echo "BUCKETS=$_bk"
} | write_state "$WORK/apps.txt"

# ---------- 音频 ----------
_audio=$(dumpsys audio 2>/dev/null)
_media=$(dumpsys media_session 2>/dev/null)

_focus=$(printf '%s\n' "$_audio" \
  | sed -n 's/.*-- pack: *\([a-zA-Z0-9_.]*\) .*/\1/p' \
  | grep -E '^[a-zA-Z0-9_.]+$' \
  | sort -u | tr '\n' ',' | sed 's/,$//')

_playing=$(printf '%s\n' "$_media" | awk '
  /package=/ { p = $0; sub(/.*package=/, "", p); sub(/[ ,].*/, "", p); cur = p }
  cur != "" && /state=PlaybackState \{state=(3|PLAYING\(3\))/ { print cur }' \
  | sort -u | tr '\n' ',' | sed 's/,$//')

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "FOCUS=$_focus"
  echo "PLAYING=$_playing"
} | write_state "$WORK/audio.txt"

# ---------- 休眠应用 ----------
# 装了包但没进程在跑 = 休眠
_sleeping=""
_sn=0
for _u in $(printf '%s\n' "$_pkgs" | awk '$1 >= 10000 {print $1}' | sort -u); do
  case " $(echo $_running_uid) " in *" $_u "*) continue ;; esac
  _pn=$(grep "^$_u " "$WORK/uid2pkg" 2>/dev/null | head -1 | awk '{print $2}')
  [ -z "$_pn" ] && continue
  case "$_pn" in
    com.android.*|android|android.*) continue ;;
    com.vivo.*|com.bbk.*|com.iqoo.*) continue ;;
  esac
  _sleeping="$_sleeping$_pn,"
  _sn=$((_sn + 1))
  [ "$_sn" -ge 100 ] && break
done
_sleeping=$(echo "$_sleeping" | sed 's/,$//')

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "COUNT=$_sn"
  echo "SLEEPING=$_sleeping"
} | write_state "$WORK/sleep.txt"
