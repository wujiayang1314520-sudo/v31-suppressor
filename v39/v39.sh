#!/system/bin/sh
# ============================================================
#  压制器 v37 —— 单文件联邦版
#
#  用法：sh v36.sh start | stop | status | doctor
#
#  拿到这一个文件就能跑，不用管目录结构。
#  内部仍按模块分段，每段顶上有中文标记，
#  想改哪一块，搜标记名即可定位。
# ============================================================
SELF="$0"

# ---- 1. 解析自身绝对路径（相对路径/软链也能跑） ----
case "$SELF" in
  */*) ;;
  *) SELF=$(command -v "$SELF" 2>/dev/null || echo "$SELF") ;;
esac
case "$SELF" in
  /*) ;;
  *) SELF=$(cd "$(dirname "$SELF")" 2>/dev/null && pwd)/$(basename "$SELF") ;;
esac
[ -r "$SELF" ] || { echo "错误：找不到自身文件 $SELF"; exit 1; }

# ---- 2. 路径可被环境变量覆盖 ----
BASE="${V36_BASE:-/data/local/tmp/v36}"
WORKD="${PROBE_WORK:-/data/local/tmp/probe_work}"
export V36_BASE="$BASE"
export PROBE_WORK="$WORKD"

VERSION="v37"

# ---- 3. 必检文件清单，解压后逐个核 ----
_NEED="lib/common.sh probes/probe_fg.sh probes/probe_temp.sh probes/probe_mem.sh probes/probe_apps.sh probes/probe_loop.sh modules/tempscript.sh modules/decide.sh modules/memguard.sh modules/press.sh modules/pdd_killer.sh modules/dsh_guard.sh modules/sender.sh modules/daemon.sh modules/watchdog.sh bin/start.sh"

# ---- 4. 自解压：按 "#【文件】路径" … "#【结束】" 切段落盘 ----
# kbox/toybox 的 awk 不按空格切中文字段，
# 所以用 sub() 剥前缀取整行，不能依赖 $2。
_extract() {
  mkdir -p "$BASE/lib" "$BASE/probes" "$BASE/modules" "$BASE/bin" 2>/dev/null
  mkdir -p "$WORKD" 2>/dev/null
  awk -v base="$BASE" '
    /^#【文件】/ { m = $0; sub(/^#【文件】/, "", m); sub(/[ \t\r]+$/, "", m); f = base "/" m; next }
    /^#【结束】$/ { f = ""; next }
    f != "" { print > f }
  ' "$SELF"

  _miss=""
  for _f in $_NEED; do
    [ -s "$BASE/$_f" ] || _miss="$_miss $_f"
  done
  if [ -n "$_miss" ]; then
    echo "解压失败，缺少：$_miss"
    echo "（检查文件是否被截断，或标记行是否被改动）"
    return 1
  fi
  chmod 755 "$BASE"/*/*.sh 2>/dev/null
  return 0
}

# ---- 5. 权限自检：Root → adb → 报错 ----
_check_perm() {
  # uid 对照：0=root 2000=shell 1000=system 2001=radio
  # 只有 0 和 2000 算「有权限」，1000/2001 是系统组件身份，不是 shell。
  _uid=$(id -u 2>/dev/null)
  if [ "$_uid" = "0" ]; then
    echo "权限：Root（最稳，不会掉）"
    return 0
  fi
  if [ "$_uid" = "2000" ]; then
    echo "权限：adb shell（已就位，掉线重连即可）"
    return 0
  fi
  # 既不是 root 也不是 shell，才去试 su / adb
  if command -v su >/dev/null 2>&1 && su -c id 2>/dev/null | grep -q "uid=0"; then
    echo "权限：Root（su 可用）"
    return 0
  fi
  if [ -n "${SERIAL:-}" ] && command -v adb >/dev/null 2>&1; then
    if adb -s "$SERIAL" devices 2>/dev/null | grep -q "device$"; then
      echo "权限：adb（经 $SERIAL）"
      return 0
    fi
  fi
  echo "错误：权限不足。当前 uid=$_uid，既不是 root 也不是 shell。"
  echo "  1) 装 Magisk/KernelSU 拿 Root；或"
  echo "  2) 用 adb shell 推上来再跑（adb push v36.sh /data/local/tmp/）"
  return 1
}

case "$1" in
  start)
    _extract || exit 1
    _check_perm || exit 1
    sh "$BASE/bin/start.sh" start
    ;;
  stop)
    # stop 只杀进程，不重写文件
    [ -f "$BASE/bin/start.sh" ] || _extract || exit 1
    sh "$BASE/bin/start.sh" stop
    ;;
  status)
    # status 只读数据，不重写文件
    [ -f "$BASE/bin/start.sh" ] || _extract || exit 1
    sh "$BASE/bin/start.sh" status
    ;;
  doctor)
    # 自检：检查各模块，缺了补起来
    _extract || exit 1
    _check_perm || exit 1
    sh "$BASE/bin/start.sh" doctor
    ;;
  *)
    echo "用法: sh $SELF start|stop|status|doctor"
    ;;
esac
exit 0

#【文件】lib/common.sh
# ------------------------------------------------------------
#  公共工具
# ------------------------------------------------------------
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
#【结束】

#【文件】probes/probe_fg.sh
# ------------------------------------------------------------
#  探头·前台
# ------------------------------------------------------------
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
#【结束】

#【文件】probes/probe_temp.sh
# ------------------------------------------------------------
#  探头·温度
# ------------------------------------------------------------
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
#【结束】

#【文件】probes/probe_mem.sh
# ------------------------------------------------------------
#  探头·内存
# ------------------------------------------------------------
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

OUT=$WORK/mem.txt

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
#【结束】

#【文件】probes/probe_apps.sh
# ------------------------------------------------------------
#  探头·应用与音频
# ------------------------------------------------------------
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

# ---------- 点击频率 ----------
# 内存吃紧要挑人杀，挑谁？挑"我平时最少点、现在还开着"的那个。
# 频率从系统 usagestats 里数 ACTIVITY_RESUMED —— 每进一次前台记一条，
# 就是用户真实点开过的次数。一次 dumpsys 0.2 秒，比逐个问包便宜。
#
# 落成 freq.txt：一行一个 "包名 次数"，次数从高到低。
# 拿不到就写空，memguard 那边会退回到"按桶档位"的老办法。
dumpsys usagestats 2>/dev/null \
  | grep 'ACTIVITY_RESUMED' \
  | grep -oE 'package=[a-zA-Z0-9_.]+' \
  | sed 's/^package=//' \
  | sort | uniq -c | sort -rn \
  | awk '{print $2, $1}' > "$WORK/freq.txt" 2>/dev/null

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

# ---------- 沉睡待压名单 ----------
# 上面那份只认"进程在跑"的应用。
# 可 30-44 档的应用恰恰是已经休眠、进程被系统收回的那批 ——
# 它们不在 ps 里，于是永远进不了 APPS，press 也就永远看不见。
# v35 压过之后它们回落不到 5/10，就一直卡在 40，却谁都不知道。
#
# 这里单独扫一遍"装了包但没进程"的应用，挑出 30-44 档的，
# 写进沉睡待压名单，press 会把它和 APPS 合起来用。
#
# 上限 DEAD_MAX（默认 80），避免一次全机查询太慢。
_dead=""
_dn=0
_DEADMAX=${APPS_DEAD_MAX:-80}
_sn_idx=0
for _pn in $(echo "$_sleeping" | tr ',' ' '); do
  [ "$_dn" -ge "$_DEADMAX" ] && break
  _b=$(cmd activity get-standby-bucket "$_pn" 2>/dev/null | head -1 | tr -d ' \r')
  is_num "$_b" || continue
  if [ "$_b" -ge 30 ] 2>/dev/null && [ "$_b" -le 44 ] 2>/dev/null; then
    _dead="$_dead$_pn:$_b,"
    _dn=$((_dn + 1))
  fi
done
_dead=$(echo "$_dead" | sed 's/,$//')

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "COUNT=$_dn"
  echo "DEAD=$_dead"
} | write_state "$WORK/sleep_press.txt"
#【结束】

#【文件】probes/probe_loop.sh
# ------------------------------------------------------------
#  探头·统一采集调度
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 一个进程，把四路采集按各自的节拍跑起来
# ============================================================
# 早先是四个独立进程（前台 / 温度 / 内存 / 应用），各自 while + sleep。
# 它们读的是同一份 ps 全表，一圈下来要扫四遍 —— 手机上这才是真开销。
#
# 这里合成一个进程，内部数秒：每一拍看哪个该跑了就跑哪个。
# 各自原来的节拍不变，只是不再各占一个常驻进程。
#
# 节拍（秒）：
#   前台  2   肉眼可见的切换要跟得上
#   温度  2   升温是秒级的事
#   内存  3
#   应用  5
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp

FG=$DIR/probe_fg.sh
TEMP=$DIR/probe_temp.sh
MEM=$DIR/probe_mem.sh
APPS=$DIR/probe_apps.sh

# 两种用法：
#   sh probe_loop.sh        自己循环到底（老用法，独立跑的时候用）
#   sh probe_loop.sh once   只跑一圈就退出（给 daemon.sh 调）
#
# daemon 是顺序调用的，如果这里不退，daemon 就卡死在这一步，
# 后面的护命、判定、执行全轮不到 —— 整个调度就停摆。
if [ "$1" = "once" ]; then
  sh "$FG"   >/dev/null 2>&1
  sh "$TEMP" >/dev/null 2>&1
  sh "$MEM"  >/dev/null 2>&1
  sh "$APPS" >/dev/null 2>&1
  exit 0
fi

_t=0
while :; do
  sh "$FG"   >/dev/null 2>&1
  sh "$TEMP" >/dev/null 2>&1

  if [ $((_t % 3)) -eq 0 ]; then
    sh "$MEM" >/dev/null 2>&1
  fi
  if [ $((_t % 5)) -eq 0 ]; then
    sh "$APPS" >/dev/null 2>&1
  fi

  _t=$((_t + 2))
  sleep 2
done
#【结束】

#【文件】modules/decide.sh
# ------------------------------------------------------------
#  模块·判定（温度 + 内存）
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 温度判定和内存判定，一个进程里顺序跑
# ============================================================
# 两者读的是各自的探头文件（temp.txt / mem.txt），写各自的结论
# （tempscript.txt / memguard.txt），彼此没有依赖也没有先后要求 ——
# 所以不必各占一个常驻进程。
#
# 节拍不同原来的：温度 3 秒、内存 5 秒。这里以 1 秒为拍，
# 数到 3 跑温度、数到 5 跑内存。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR

TS=$DIR/tempscript.sh
MG=$DIR/memguard.sh

# once：只跑一轮就退出，给 daemon.sh 调。
# 不带 once 时自己循环到底，独立跑的时候用。
if [ "$1" = "once" ]; then
  sh "$TS" >/dev/null 2>&1
  sh "$MG" >/dev/null 2>&1
  exit 0
fi

_t=0
while :; do
  sh "$TS" >/dev/null 2>&1
  if [ $((_t % 5)) -eq 0 ]; then
    sh "$MG" >/dev/null 2>&1
  fi
  _t=$((_t + 3))
  sleep 3
done
#【结束】

#【文件】modules/tempscript.sh
# ------------------------------------------------------------
#  模块·温度判定
# ------------------------------------------------------------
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


# 阈值，单位 °C
HOT_CPU=${HOT_CPU:-90}
WARM_CPU=${WARM_CPU:-80}
HOT_SKIN=${HOT_SKIN:-50}
WARM_SKIN=${WARM_SKIN:-47}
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
#【结束】

#【文件】modules/memguard.sh
# ------------------------------------------------------------
#  模块·内存守护（v40 一体化重写）
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 内存守护：决定"该不该动手、动到什么程度、动谁"。
#
# 一个模块只干一件事，但这件事分三层，按顺序判断：
#
#   ① 测压  内存和 swap 现在什么水平，够不够吃紧
#   ② 定档  吃紧到什么程度，连续几次才算数
#   ③ 点人  真要动手时，杀谁
#
# 三层之间没有回头路：测压不通过就结束，定档不出手就不点人。
# ============================================================
# 规则一：不吃紧就不动
#   内存 < 65% 且 swap 不异常 → 0 档，什么都不做。
#   宁可少清一次，也不要平白无故杀应用。
#
# 规则二：连续吃紧才升级
#   单次波动不算事。连续 SUSTAIN 次（默认 2）落在同一档位才动手。
#   上一轮刚动过手、这一轮还是同一档位，走冷却（默认 120 秒）。
#   档位一旦变化（0→1、1→2、2→3），说明压力真的上去了，立刻放行。
#   冷却只挡"同一档位反复清"，不挡第一次提档 —— 老版本把这两件事
#   混在一起，一提档就把冷却时间写成当前时间，结果 120 秒里一直报
#   "冷却中"、档位归 0，press 永远等不到活干。
#
# 规则三：杀谁按点击频率排
#   内存吃紧要挑人杀，挑"我平时最少点、现在还开着"的那个。
#   依据是 freq.txt 里系统记的 ACTIVITY_RESUMED 次数 —— 每进一次前台
#   记一条，就是用户真实点开过的次数。点得越少 = 越不常用 = 越该飞。
#
#   不参与挑选的：
#     · 绝对保护名单（DSH / WorkBuddy / 微信 —— 杀了自己先瘫）
#     · 前台和可见的（正在用的不能杀）
#     · 正在放音的（杀了他音乐就断）
#     · 桶在 5/10 的（系统认定的活跃应用，动了没意义）
#     · 系统应用和厂商应用（动了会出事，收益也低）
#
#   档位决定杀几个：1 档杀 1 个，2 档杀 3 个，3 档全杀。
#
# 输出 memguard.txt：TIER / MEM / SWAP / WHY / VICTIMS
#   VICTIMS 是逗号分隔的包名，press 照着这份名单执行，不再自己挑人。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

# ------------------------------------------------------------
# 配置
# ------------------------------------------------------------
# 档位阈值（内存占用百分比）
#
# 老阈值 65/75/85 太激进了。Android 上 65% 是很日常的水位 ——
# 内核把空闲内存拿去做缓存（Cached），MemAvailable 才是真能用的量。
# 实测 15GB 的机器常年 65% 上下，这时候系统一点都不紧张，
# 拿它当"内存吃紧"去杀应用，等于把正常状态误判成告急。
#
# 按 Android 自己的 LMK 节奏，真正开始回收通常在 80% 以上。
# 这里对齐：
#   80%  轻压，杀 1 个最不常用的
#   87%  中压，杀 3 个
#   93%  重压，全杀
#
# 低于 80% 一律不动 —— 让应用安安静静待机，这才是常态。
T1=${T1:-80}
T2=${T2:-87}
T3=${T3:-93}
# swap 提档：swap 本身高到这个数，或者比内存占用高出一大截，才提一档。
# 手机有 8GB swap，用掉一半多很正常，不能当告急信号。
SWAP_HIGH=${SWAP_HIGH:-90}
SWAP_GAP=${SWAP_GAP:-15}
# 连续几次吃紧才动手
SUSTAIN=${SUSTAIN:-2}
# 同档冷却秒数
COOLDOWN=${COOLDOWN:-120}
# 内存数据最多旧多少秒
MAX_AGE=${MAX_AGE:-20}

STATE_F=$WORK/memguard.state
MEM_F=$WORK/mem.txt
_now=$(date +%s 2>/dev/null)

# ------------------------------------------------------------
# 绝对保护名单：这些应用永远不进候选
# ------------------------------------------------------------
PROTECTED="io.github.ccch1mneyyy.dsh_app
com.workbuddy2api.panel
com.tencent.workbuddy.app
com.tencent.mm
com.tencent.mobileqq
com.eg.android.AlipayGphone
com.android.systemui
com.android.phone
com.android.incallui
com.android.settings
com.android.bluetooth
com.android.nfc
com.android.keychain
com.google.android.gms
com.google.android.gsf
com.sohu.inputmethod.sogou
com.vivo.pushservice
com.omarea.vtools
me.piebridge.brevent
moe.shizuku.privileged.api
io.wallpaperengine.weclient
com.deepseek.chat"

is_protected() {
  case "
$PROTECTED" in *"
$1"*) return 0 ;; esac
  return 1
}

# 系统/厂商应用：不动。杀了会出事，收益也低。
is_system() {
  case "$1" in
    com.android.*|android|android.*) return 0 ;;
    com.vivo.*|com.bbk.*|com.iqoo.*|com.mediatek.*) return 0 ;;
    com.google.android.*) return 0 ;;
  esac
  return 1
}

in_list() {
  case ",$1," in *",$2,"*) return 0 ;; esac
  return 1
}

# ------------------------------------------------------------
# 读上次状态
# ------------------------------------------------------------
HITS=0
LAST=0
PREV_TIER=0
if [ -s "$STATE_F" ]; then
  HITS=$(read_state "$STATE_F" HITS); is_num "$HITS" || HITS=0
  LAST=$(read_state "$STATE_F" LAST); is_num "$LAST" || LAST=0
  PREV_TIER=$(read_state "$STATE_F" TIER); is_num "$PREV_TIER" || PREV_TIER=0
fi

save_state() {
  {
    echo "HITS=$HITS"
    echo "LAST=$LAST"
    echo "TIER=$TIER"
    echo "STAMP=$_now"
  } | write_state "$STATE_F"
}

# 统一出口：任何一条路径结束时都走这里，保证 memguard.txt 永远是完整的。
# 提前退出时也必须重写 VICTIMS=，否则上一轮的名单会留在文件里，
# press 会照着旧名单继续杀人。
emit() {
  {
    echo "OK=1"
    echo "STAMP=$_now"
    echo "TIER=$TIER"
    echo "MEM=$_mem"
    echo "SWAP=$_swap"
    echo "WHY=$WHY"
    echo "VICTIMS=$VICTIMS"
  } | write_state "$WORK/memguard.txt"
}

# ------------------------------------------------------------
# ① 测压
# ------------------------------------------------------------
TIER=0
VICTIMS=""
_mem=""
_swap=""
WHY=""

if data_stale "$MEM_F" "$MAX_AGE"; then
  HITS=0
  WHY="内存数据过期"
  save_state; emit; exit 0
fi

if [ "$(read_state "$MEM_F" OK)" != "1" ]; then
  HITS=0
  WHY="内存数据不可用"
  save_state; emit; exit 0
fi

_mem=$(read_state "$MEM_F" MEM)
_swap=$(read_state "$MEM_F" SWAP)
is_num "$_mem" || { HITS=0; WHY="内存值无效"; save_state; emit; exit 0; }
is_num "$_swap" || _swap=-1

# ------------------------------------------------------------
# ② 定档
# ------------------------------------------------------------
_t=0
[ "$_mem" -ge "$T1" ] 2>/dev/null && _t=1
[ "$_mem" -ge "$T2" ] 2>/dev/null && _t=2
[ "$_mem" -ge "$T3" ] 2>/dev/null && _t=3

# swap 提档：只提一次，不叠加，已经到 3 档就不动了
if [ "$_swap" -ge 0 ] 2>/dev/null; then
  _up=0
  [ $(( _swap - _mem )) -ge "$SWAP_GAP" ] 2>/dev/null && _up=1
  [ "$_swap" -ge "$SWAP_HIGH" ] 2>/dev/null && _up=1
  if [ "$_up" = "1" ] && [ "$_t" -lt 3 ]; then
    _t=$((_t + 1))
  fi
fi

if [ "$_t" -eq 0 ]; then
  HITS=0
  WHY="内存 ${_mem}% 不吃紧"
  save_state; emit; exit 0
fi

HITS=$((HITS + 1))

# 同档冷却：只有"上一轮动过手、这一轮还是同一档"才挡
if [ "$LAST" -gt 0 ] 2>/dev/null && [ "$PREV_TIER" = "$_t" ] 2>/dev/null; then
  _since=$((_now - LAST))
  if [ "$_since" -lt "$COOLDOWN" ] 2>/dev/null; then
    HITS=0
    WHY="同档冷却中 ${_since}/${COOLDOWN}s"
    save_state; emit; exit 0
  fi
fi

if [ "$HITS" -lt "$SUSTAIN" ]; then
  WHY="内存 ${_mem}% ${HITS}/${SUSTAIN} 次"
  save_state; emit; exit 0
fi

TIER=$_t
LAST=$_now
HITS=0
WHY="内存 ${_mem}% swap ${_swap}% 执行 ${TIER} 档"

# ------------------------------------------------------------
# ③ 点人
# ------------------------------------------------------------
# TIER=0 表示内存不吃紧，这时候一个都不该挑。
# 老版本这里写的是 case 的 *) 分支给 9999，TIER=0 也会走进去，
# 结果把候选全挑进 VICTIMS，press 照着名单一路杀 ——
# 内存明明只有 70%，日志里却全是「内存紧张 进程N→0」。
# 这一句必须在挑人之前，让 TIER=0 直接收工。
if [ "$TIER" -eq 0 ]; then
  save_state
  emit
  exit 0
fi

case "$TIER" in
  1) _quota=1 ;;
  2) _quota=3 ;;
  *) _quota=9999 ;;
esac

_fg=$(read_state "$WORK/foreground.txt" FG)
_vis=$(read_state "$WORK/foreground.txt" VISIBLE)
_focus=$(read_state "$WORK/audio.txt" FOCUS)
_play=$(read_state "$WORK/audio.txt" PLAYING)
_apps=$(read_state "$WORK/apps.txt" APPS)
_bk=$(read_state "$WORK/apps.txt" BUCKETS)

# 候选：开着的、非保护、非系统、不在前台/可见、不在放音、桶在 30 以上
_cand=""
for _p in $(printf '%s\n' "$_apps" | tr ',' ' '); do
  [ -z "$_p" ] && continue
  is_protected "$_p" && continue
  is_system "$_p" && continue
  [ "$_p" = "$_fg" ] && continue
  in_list "$_vis" "$_p" && continue
  in_list "$_focus" "$_p" && continue
  in_list "$_play" "$_p" && continue
  _b=$(printf '%s\n' "$_bk" | tr ',' '\n' | grep "^$_p:" | head -1 | cut -d: -f2)
  is_num "$_b" || continue
  [ "$_b" -ge 30 ] 2>/dev/null || continue
  _cand="$_cand$_p,"
done
_cand=$(printf '%s' "$_cand" | sed 's/,$//')

# 按点击次数升序排：次数少的在前，最先被杀。
# freq.txt 里查不到的按 0 算 —— 从没点过的，最该飞。
if [ -n "$_cand" ]; then
  _vn=0
  for _p in $(
    for _p in $(printf '%s\n' "$_cand" | tr ',' ' '); do
      _f=$(awk -v p="$_p" '$1==p {print $2; exit}' "$WORK/freq.txt" 2>/dev/null)
      is_num "$_f" || _f=0
      echo "$_f $_p"
    done | sort -n -k1,1 | awk '{print $2}'
  ); do
    [ "$_vn" -ge "$_quota" ] && break
    VICTIMS="$VICTIMS$_p,"
    _vn=$((_vn + 1))
  done
  VICTIMS=$(printf '%s' "$VICTIMS" | sed 's/,$//')
fi

save_state
emit
exit 0
#【结束】

#【文件】modules/enforce.sh
# ------------------------------------------------------------
#  模块·执行（拼多多专杀 + 全局压制）
# ------------------------------------------------------------
#!/usr/bin/env bash
#!/system/bin/sh
# ============================================================
# 专杀和压制，一个进程里按拍子跑
# ============================================================
# 两者读的是同一份数据（apps.txt / foreground.txt），只是节奏不同：
#   专杀 8 秒一次，要跟得住拼多多偷跑
#   压制 20 秒一次，全局的，不用那么急
#
# 合成一个进程：以 8 秒为一拍，每拍先跑专杀；数到 3 拍（24 秒）
# 再跑一次压制。专杀的节奏一点没变，压制的间隔从 20 秒变成 24 秒 ——
# 它本来就不是精确计时的活，差这几秒没有影响。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR

PDDK=$DIR/pdd_killer.sh
PRESS=$DIR/press.sh

# once：专杀和压制各跑一次就退出，给 daemon.sh 调。
if [ "$1" = "once" ]; then
  sh "$PDDK" >/dev/null 2>&1
  sh "$PRESS" >/dev/null 2>&1
  exit 0
fi

_t=0
while :; do
  sh "$PDDK" >/dev/null 2>&1
  if [ $((_t % 3)) -eq 0 ]; then
    sh "$PRESS" >/dev/null 2>&1
  fi
  _t=$((_t + 1))
  sleep 8
done
#【结束】

#【文件】modules/pdd_killer.sh
# ------------------------------------------------------------
#  模块·拼多多专杀
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# v37 modules/pdd_killer.sh —— 拼多多专杀
# ============================================================
# 规矩只有一条：
#   只要它在后台（不在前台），就把它所有进程杀掉。
#
# 「所有进程」包括主进程、push、服务、各路子进程 —— 认的是 uid，
# 不认名字，所以不管它用什么名字起都跑不掉。
#
# 杀掉之后还会做三件事：
#   1. appops 两个 op 全设 ignore（退回后台能力）
#   2. 待机桶压到 restricted
#   3. 清缓存目录（只清 cache / code_cache，不碰账号数据）
#
# 数据不新就不动手 —— 拿旧情报开枪这种事不能干。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

PDD=com.xunmeng.pinduoduo
STALE=${PDD_STALE:-15}     # 应用探头数据超过这么多秒就不用
_now=$(date +%s 2>/dev/null)

# ---------- 取数：直接读应用探头和前台探头 ----------
# 不再有单独的拼多多探头。数据源就是应用探头给的 APPS 和前台探头给的 FG。
_apps_f=$WORK/apps.txt
if data_stale "$_apps_f" "$STALE"; then
  { echo "OK=0"; echo "STAMP=$_now"; echo "REASON=apps_stale"; } | write_state "$WORK/pdd_kill.txt"
  exit 4
fi

_ok=$(read_state "$_apps_f" OK)
[ "$_ok" = "1" ] || {
  { echo "OK=0"; echo "STAMP=$_now"; echo "REASON=apps_bad"; } | write_state "$WORK/pdd_kill.txt"
  exit 5
}

# 抓关键名：包名本体和它的所有分身
_procs=$(read_state "$_apps_f" APPS | tr ',' '\n' | awk -v p="$PDD" '
  $0 == p || index($0, p ":") == 1 { print }
' | sort -u | tr '\n' ',' | sed 's/,$//')

_cnt=$(printf '%s\n' "$_procs" | tr ',' '\n' | grep -c . 2>/dev/null)
is_num "$_cnt" || _cnt=0

# 前台只认前台探头的结论
_fg=0
_fgf=$WORK/foreground.txt
if [ -s "$_fgf" ]; then
  _f=$(read_state "$_fgf" FG)
  [ "$_f" = "$PDD" ] && _fg=1
  _v=$(read_state "$_fgf" VISIBLE)
  case ",$_v," in *",$PDD,"*) _fg=1 ;; esac
fi

# ---------- 在前台就放它一马 ----------
if [ "$_fg" = "1" ]; then
  {
    echo "OK=1"
    echo "STAMP=$_now"
    echo "STATE=fg"
    echo "KILLED=0"
    echo "COUNT=$_cnt"
    echo "PROCS=$_procs"
  } | write_state "$WORK/pdd_kill.txt"
  exit 0
fi

# ---------- 后台：一个不留 ----------
# 动手前再确认一次：从探头采样到真正杀，中间有十几秒，
# 用户完全可能在这段时间里把拼多多切回前台。
if [ "$_cnt" -gt 0 ]; then
  _act2=$(dumpsys activity activities 2>/dev/null)
  if [ -n "$_act2" ]; then
    _now_fg=$(printf '%s\n' "$_act2" \
      | sed -n 's/.*mResumedActivity.*u[0-9]* \([a-zA-Z0-9_.]*\)\/.*/\1/p' | head -1)
    [ -z "$_now_fg" ] && _now_fg=$(printf '%s\n' "$_act2" \
      | sed -n 's/.*ResumedActivity.*u[0-9]* \([a-zA-Z0-9_.]*\)\/.*/\1/p' | head -1)
    [ -z "$_now_fg" ] && _now_fg=$(printf '%s\n' "$_act2" \
      | sed -n 's/.*mCurrentFocus.* \([a-zA-Z0-9_.]*\)\/.*/\1/p' | head -1)
    if [ "$_now_fg" = "$PDD" ] || printf '%s\n' "$_act2" | grep -q "$PDD/.*visible=true"; then
      {
        echo "OK=1"
        echo "STAMP=$_now"
        echo "STATE=fg_late"
        echo "KILLED=0"
        echo "COUNT=$_cnt"
        echo "PROCS=$_procs"
      } | write_state "$WORK/pdd_kill.txt"
      exit 0
    fi
  fi
fi

_killed=0
if [ "$_cnt" -gt 0 ] && [ -n "$_procs" ]; then
  # 按进程名杀：进程列表是应用探头给的，里面已经是包名和它的分身。
  for _p in $(printf '%s\n' "$_procs" | tr ',' ' '); do
    [ -z "$_p" ] && continue
    pkill -9 -f "$_p" 2>/dev/null
  done

  # 兜底：am force-stop 按包名清，分身也一起带走
  am force-stop "$PDD" >/dev/null 2>&1
  sleep 1

  _killed=$_cnt
fi

# ---------- 断它的后台能力 ----------
# appops 一次带两个 op 只生效第一个，必须拆开
for _op in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
  cmd appops set "$PDD" "$_op" ignore >/dev/null 2>&1
done
cmd activity set-standby-bucket --user 0 "$PDD" restricted >/dev/null 2>&1

# ---------- 清缓存（只清缓存，不碰数据）----------
for _d in cache code_cache; do
  _p="/data/data/$PDD/$_d"
  [ -d "$_p" ] && rm -rf "$_p" 2>/dev/null
done
for _p in "/sdcard/Android/data/$PDD/cache" \
          "/sdcard/Android/data/$PDD/files/cache"; do
  [ -d "$_p" ] && rm -rf "$_p" 2>/dev/null
done

# ---------- 记账 ----------
_n=$(cat "$WORK/pdd_kill.count" 2>/dev/null | tr -d ' \r\n')
is_num "$_n" || _n=0
_n=$((_n + 1))
echo "$_n" > "$WORK/pdd_kill.count" 2>/dev/null

if [ "$_killed" -gt 0 ]; then
  echo "$(date '+%H:%M:%S') 杀  $PDD  ${_killed}个进程 第${_n}次" >> "$WORK/press.log"
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "STATE=killed"
  echo "KILLED=$_killed"
  echo "COUNT=$_cnt"
  echo "PROCS=$_procs"
  echo "TIMES=$_n"
} | write_state "$WORK/pdd_kill.txt"

exit 0
#【结束】

#【文件】modules/dsh_guard.sh
# ------------------------------------------------------------
#  模块·DSH 护命（看和拉合成一个）
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 看它还在不在，不在就立刻拉起来
# ============================================================
# 早先分成两个进程：探头每 3 秒看一次，护命每 4 秒拉一次。
# 两个节奏不同步，从发现它没了到真正去拉，中间最多白等七八秒 ——
# 护命最要紧的就是快，等不起。
#
# 合成一个之后：看一眼，没了就当场拉，不用等下一轮。
#
# 省开销的做法保留：平时不拉进程表。
#   日志里没有可疑记录、上次也还活着 —— 这一轮就不查。
#   只有可疑或上次不在时，才真去扫一遍 ps。
#
# 输出 $WORK/dsh_alive.txt 和 dsh_guard.txt（保持原格式，别的地方还在读）。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

DSH=io.github.ccch1mneyyy.dsh_app
TARGET=io.github.ccch1mneyyy.dsh_app/.MainActivity

# 主心骨不止一个。workbuddy 和 DSH 一样，没了这俩就聊不了天。
# 实测只有一个包：com.workbuddy2api.panel（uid 10275）。
# 早先以为还有个 com.tencent.workbuddy.app，pm list 里根本查不到 ——
# am start 必然失败，但 ps|grep -c 会数到别的进程，于是脚本误报"拉起来了"。
# 只守这一个，别再加臆想出来的包名。
WB1=com.workbuddy2api.panel
WB1_T=com.workbuddy2api.panel/.MainActivity

_now=$(date +%s 2>/dev/null)

# ---------- uid ----------
_uid=$(awk -v p="$DSH" '$2==p {print $1; exit}' "$WORK/uidmap" 2>/dev/null)
if ! is_num "$_uid"; then
  _uid=$(pm list packages -U 2>/dev/null | awk -v p="$DSH" '
    { l = $0; sub(/^package:/, "", l)
      n = l; sub(/ .*$/, "", n)
      if (n != p) next
      u = l; sub(/^.*uid:/, "", u); sub(/,.*$/, "", u); sub(/[^0-9].*$/, "", u)
      print u; exit }')
fi

# ---------- 第一层：日志里有没有可疑事件 ----------
_suspect=0
if command -v logcat >/dev/null 2>&1; then
  _hit=$(logcat -d -t 60 -b events 2>/dev/null | grep -E "$DSH" | grep -iE 'kill|died|force|stop' | tail -1)
  [ -n "$_hit" ] && _suspect=1
fi

# ---------- 第二层：进程表 ----------
# 平时不查，只在可疑或上次不在的时候才查。
_prev_alive=$(read_state "$WORK/dsh_alive.txt" ALIVE)
_alive=1
_cnt=0
_procs=""

if [ "$_suspect" = "1" ] || [ "$_prev_alive" != "1" ] || [ -z "$_prev_alive" ]; then
  if is_num "$_uid"; then
    # 按进程名精确匹配，不用 uid。
    #
    # 老版用 awk '$1==uid' 数进程，结果把 adb 也数进来了：
    # adb shell 是以 App 的 uid 跑的，ps 里显示成 "10597 adb"，
    # 于是只要有人连着 adb，这个 uid 下永远有进程，
    # 检测永远判"活着"，DSH 真死了也不会拉。
    # 现在只认名字以包名开头的进程（含 :子进程），adb 不算。
    _procs=$(ps -A -o NAME 2>/dev/null | awk -v p="$DSH" '
      NR>1 && (index($1, p) == 1) { print $1 }' | grep -v '^$' | sort -u)
    _cnt=$(printf '%s\n' "$_procs" | grep -c . 2>/dev/null)
    is_num "$_cnt" || _cnt=0
    [ "$_cnt" -gt 0 ] && _alive=1 || _alive=0
  else
    # 拿不到 uid 就别下结论，维持上一次的判断
    _alive=$([ "$_prev_alive" = "0" ] && echo 0 || echo 1)
  fi
else
  # 没可疑、上次还活着：不扫表，但也不能把旧结论原样抄下去。
  #
  # 老版这里直接 read_state 拿 PROCS / COUNT 沿用，结果一次算错就永远错：
  # 某轮把 adb 数成了 DSH，PROCS=adb 写进文件，之后只要 DSH 没出可疑日志，
  # 每轮都把这个错值抄一遍，dsh_alive.txt 里永远是 "PROCS=adb COUNT=5"。
  # 现在改成：仍然不扫全表，但按名字重新确认一次，至少不会把 adb 当 DSH。
  _procs=$(ps -A -o NAME 2>/dev/null | awk -v p="$DSH" '
    NR>1 && (index($1, p) == 1) { print $1 }' | grep -v '^$' | sort -u)
  _cnt=$(printf '%s\n' "$_procs" | grep -c . 2>/dev/null)
  is_num "$_cnt" || _cnt=0
  [ "$_cnt" -gt 0 ] && _alive=1 || _alive=0
fi

# 记账：累计被杀次数
_died=$(read_state "$WORK/dsh_alive.txt" DIED)
is_num "$_died" || _died=0
if [ "$_prev_alive" = "1" ] && [ "$_alive" = "0" ]; then
  _died=$((_died + 1))
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "ALIVE=$_alive"
  echo "COUNT=$_cnt"
  echo "PROCS=$_procs"
  echo "DIED=$_died"
  echo "SUSPECT=$_suspect"
} | write_state "$WORK/dsh_alive.txt"

# ---------- workbuddy 一起守 ----------
# 必须在"DSH 还活着就提前 exit"之前跑。
# 它和 DSH 是一个命：面板进程没了，对话就断了。
#
# 拉起方式用 am start-activity --background：不弹到前台，不打断用户。
# 老版直接 am start，一拉就把界面顶到最前面，正在看视频都会被踢走。
# 判定存活也改了：按 uid 数进程，不再用 ps|grep -c "$包名" ——
# 那个写法会把 grep 自己算进去，永远 >=1，于是永远"活着"。
_wb_uid=$(awk -v p="$WB1" '$2==p {print $1; exit}' "$WORK/uidmap" 2>/dev/null)
is_num "$_wb_uid" || _wb_uid=$(pm list packages -U 2>/dev/null | awk -v p="$WB1" '
  { l=$0; sub(/^package:/,"",l); n=l; sub(/ .*$/,"",n); if(n!=p) next
    u=l; sub(/^.*uid:/,"",u); sub(/,.*$/,"",u); sub(/[^0-9].*$/,"",u); print u; exit }')

_wb_alive() {
  # 按进程名精确匹配。不能用 uid —— adb shell 也挂在同一个 uid 下，
  # ps 里显示成 "adb"，一数就永远"活着"。
  _n=$(ps -A -o NAME 2>/dev/null | awk -v p="$WB1" '
    NR>1 && (index($1, p) == 1) { c++ } END { print c+0 }')
  is_num "$_n" || _n=0
  [ "$_n" -gt 0 ]
}

_wb_pull() {
  _wn=0
  _wi=0
  while [ "$_wi" -lt 3 ]; do
    am start-activity --background -n "$WB1_T" >/dev/null 2>&1 \
      || am start -n "$WB1_T" >/dev/null 2>&1
    sleep 2
    if _wb_alive; then _wn=1; break; fi
    _wi=$((_wi + 1))
  done
  echo "$_wn"
}

_wb_out=""
_wb_pulled=0
if _wb_alive; then
  _wb_out="$WB1:alive"
else
  _won=$(_wb_pull)
  if [ "$_won" = "1" ]; then
    _wb_pulled=1
    _wb_out="$WB1:pulled"
    echo "$(date '+%H:%M:%S') 拉  $WB1  workbuddy已恢复(后台)" >> "$WORK/press.log"
  else
    _wb_out="$WB1:failed"
    echo "$(date '+%H:%M:%S') 拉  $WB1  workbuddy三次没起来" >> "$WORK/press.log"
  fi
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "PULLED=$_wb_pulled"
  echo "STATE=$_wb_out"
} | write_state "$WORK/wb_guard.txt"

# ---------- 它没了就当场拉 ----------
if [ "$_alive" = "1" ] && [ "$_cnt" -gt 0 ]; then
  {
    echo "OK=1"
    echo "STAMP=$_now"
    echo "STATE=alive"
    echo "PULLED=0"
  } | write_state "$WORK/dsh_guard.txt"
  exit 0
fi

_pulled=0
_i=0
while [ "$_i" -lt 3 ]; do
  am start -n "$TARGET" >/dev/null 2>&1
  sleep 2
  _check=$(ps -A -o NAME 2>/dev/null | grep -c "$DSH" 2>/dev/null)
  is_num "$_check" || _check=0
  if [ "$_check" -gt 0 ]; then
    _pulled=1
    break
  fi
  _i=$((_i + 1))
done

_n=$(cat "$WORK/dsh_guard.count" 2>/dev/null | tr -d ' \r\n')
is_num "$_n" || _n=0
if [ "$_pulled" = "1" ]; then
  _n=$((_n + 1))
  echo "$_n" > "$WORK/dsh_guard.count" 2>/dev/null
  echo "$(date '+%H:%M:%S') 拉  $DSH  已恢复 第${_n}次" >> "$WORK/press.log"
else
  echo "$(date '+%H:%M:%S') 拉  $DSH  三次没起来" >> "$WORK/press.log"
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "STATE=$([ "$_pulled" = "1" ] && echo pulled || echo failed)"
  echo "PULLED=$_pulled"
  echo "TIMES=$_n"
} | write_state "$WORK/dsh_guard.txt"

exit 0
#【结束】


#【文件】modules/daemon.sh
# ------------------------------------------------------------
#  模块·主调度（v40 一体化）
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 一个进程管全部。
#
# 老结构是五个独立常驻：采集 2s、判定 3s、护命 4s、执行 8s、发送 2s。
# 五个 while 外壳各自 sleep，光外壳就占五份内存和五套唤醒，
# 而它们读的是同一批文件、用的是同一批数据 —— 没有理由分开。
#
# 现在合成一个拍子循环，基准拍 2 秒：
#
#   拍 0   采集 + 护命 + 判定 + 执行 + 发送
#   拍 1   采集 + 护命 + 判定 + 发送
#   拍 2   采集 + 护命 + 判定 + 执行 + 发送
#   拍 3   采集 + 护命 + 判定 + 发送
#   拍 4   采集 + 护命 + 判定 + 执行 + 发送   （循环）
#
# 折算下来的实际间隔：
#   采集  2 秒（不变）
#   护命  2 秒（原来 4 秒，反而更快了 —— 命脉该跟得紧）
#   判定  2 秒（原来 3 秒）
#   执行  8 秒（不变）
#   发送  2 秒（不变）
#
# 顺序不能换：
#   采集必须先跑 —— 后面的全读它落的数据。
#   护命排在采集之后、判定之前 —— 它只管 DSH 和 WorkBuddy，
#   不依赖任何判定结果，越早检查越安全。
#   判定再执行 —— 先定档位和名单，再动手。
#   发送最后 —— 把这一轮的结果推出去。
#
# 每个子脚本都是独立进程（sh 调起），挂了不影响下一拍。
# 单个脚本超时不处理 —— 它自己内部有数据新鲜度闸门，
# 读不到新数据就什么都不做，不会卡死。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

PROBE=$DIR/../probes/probe_loop.sh
GUARD=$DIR/dsh_guard.sh
DECIDE=$DIR/decide.sh
ENFORCE=$DIR/enforce.sh
SEND=$DIR/sender.sh

# 基准拍（秒）
BEAT=${BEAT:-2}
# 执行模块每几拍跑一次（4 拍 × 2 秒 = 8 秒）
ENFORCE_EVERY=${ENFORCE_EVERY:-4}

# ------------------------------------------------------------
# 防重叠：同一时间只允许一个 daemon 在跑
# ------------------------------------------------------------
# 看门狗可能误判（进程名截断、瞬时重启），拉了两份调度器出来。
# 两份同时采集、同时压制，数据互相覆盖，比不跑还糟。
LOCK=$WORK/daemon.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  _lt=0
  [ -d "$LOCK" ] && _lt=$(stat -c %Y "$LOCK" 2>/dev/null)
  is_num "$_lt" || _lt=0
  _now=$(date +%s 2>/dev/null)
  is_num "$_now" || _now=0
  if [ "$_lt" -gt 0 ] && [ $((_now - _lt)) -gt 120 ]; then
    rmdir "$LOCK" 2>/dev/null
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

_t=0
while :; do
  # ① 采集：每拍都跑，后面全依赖它
  # 必须带 once —— 不带的话 probe_loop 自己 while 到底，
  # daemon 卡在这一行，护命和判定永远轮不到。
  sh "$PROBE" once >/dev/null 2>&1

  # ② 护命：每拍都跑，命脉不能等
  sh "$GUARD" >/dev/null 2>&1

  # ③ 判定：每拍都跑，代价小
  sh "$DECIDE" once >/dev/null 2>&1

  # ④ 执行：每 ENFORCE_EVERY 拍跑一次
  if [ $((_t % ENFORCE_EVERY)) -eq 0 ]; then
    sh "$ENFORCE" once >/dev/null 2>&1
  fi

  # ⑤ 发送：每拍都跑。sender 默认就是 push 单次，不带 watch
  sh "$SEND" push >/dev/null 2>&1

  _t=$((_t + 1))
  [ "$_t" -ge 100000 ] && _t=0
  sleep "$BEAT"
done
#【结束】

#【文件】modules/watchdog.sh
# ------------------------------------------------------------
#  模块·调度器看门狗
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 只干一件事：调度器没了，把它拉起来。
#
# 为什么需要它：
#   五个循环合成一个调度器之后，调度器成了单点。
#   它要是挂了，采集、护命、判定、执行、发送全停 ——
#   包括 WorkBuddy 的护命，那是聊天命脉。
#
#   所以外面必须有人盯着。这一层就是。
#
# 跟外层 watchdog.sh 的分工：
#   外层  盯整个 v39（心跳 .last_body），停了就 v39 start
#   内层  只盯 daemon.sh 这一个进程，没了就补一个
#   外层管"全死了怎么办"，内层管"调度器单独死了怎么办"。
#
# 判断方式：数进程名。不用心跳文件 —— 心跳有延迟，
# 调度器刚死的那几秒心跳还没过期，内层就已经能发现它不在。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

DAEMON=$DIR/daemon.sh

# ------------------------------------------------------------
# 防重叠：同一时间只允许一个 watchdog 在跑
# ------------------------------------------------------------
# 外层 while 每 10 秒会调一次，如果上一次还没跑完（正在拉 daemon、
# 等 3 秒验证），两次就会叠在一起 —— 两个 watchdog 同时判
# "daemon 不在"，各拉一个，结果起两份调度器，数据互相覆盖。
#
# 用 mkdir 做原子锁：mkdir 成功才算拿到锁，失败说明已经有人在跑。
LOCK=$WORK/watchdog.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  # 锁可能是上次异常退出留下的。超过 60 秒就认为失效，强行接管。
  _lt=0
  [ -d "$LOCK" ] && _lt=$(stat -c %Y "$LOCK" 2>/dev/null)
  is_num "$_lt" || _lt=0
  _now=$(date +%s 2>/dev/null)
  is_num "$_now" || _now=0
  if [ "$_lt" -gt 0 ] && [ $((_now - _lt)) -gt 60 ]; then
    rmdir "$LOCK" 2>/dev/null
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
# 退出时释放锁
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# 调度器在不在：数进程名，排除自己
alive() {
  _n=$(ps -A -o ARGS 2>/dev/null \
    | grep -F "$DAEMON" \
    | grep -v "watchdog" \
    | grep -v "grep" \
    | wc -l)
  is_num "$_n" || _n=0
  [ "$_n" -gt 0 ]
}

if alive; then
  {
    echo "OK=1"
    echo "STAMP=$(date +%s 2>/dev/null)"
    echo "STATE=alive"
    echo "PULLED=0"
  } | write_state "$WORK/watchdog.txt"
  exit 0
fi

# 不在就拉。setsid 让它脱离当前会话，别跟着一起死。
setsid sh "$DAEMON" </dev/null >/dev/null 2>&1 &
sleep 3

if alive; then
  echo "$(date '+%H:%M:%S') 拉  调度器  看门狗已恢复" >> "$WORK/press.log"
  {
    echo "OK=1"
    echo "STAMP=$(date +%s 2>/dev/null)"
    echo "STATE=pulled"
    echo "PULLED=1"
  } | write_state "$WORK/watchdog.txt"
else
  echo "$(date '+%H:%M:%S') 拉  调度器  看门狗拉起失败" >> "$WORK/press.log"
  {
    echo "OK=1"
    echo "STAMP=$(date +%s 2>/dev/null)"
    echo "STATE=failed"
    echo "PULLED=0"
  } | write_state "$WORK/watchdog.txt"
fi
exit 0
#【结束】

#【文件】modules/press.sh
# ------------------------------------------------------------
#  模块·压制执行（v40 一体化重写）
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# 压制执行：把"该压的"压下去，"正在用的"放出来。
#
# 一个模块，一条主线，四步走完：
#
#   ① 取数    读 apps / audio / foreground / memguard / sleep_press
#             数据不新就不动手 —— 拿过期情报开枪，打中的都是自己人。
#
#   ② 定人    两种模式，二选一：
#             · 内存吃紧（memguard 给了 VICTIMS）
#               → 只处理这份名单，名单是 memguard 按点击频率排好的
#             · 内存不紧（没有 VICTIMS）
#               → 走常规流程，逐个应用看桶决定压不压
#
#   ③ 裁决    顺序钉死，不能换：
#             保护名单 > 在用 > 在放音 > 待机桶
#             前三条任何一条命中就是"不动"，只有三条全过才看桶。
#             （老版本把音频判断埋在桶判断后面，桶已经是 45 的应用
#              在桶那一步就被 continue 掉，永远走不到放音放行 ——
#              酷狗被压到 45 又在放歌，卡死在那儿谁也管不到。）
#
#   ④ 落账    一条一条写日志，最后落 press.txt
#
# ------------------------------------------------------------
# 压制分两级，不是一上来就杀
# ------------------------------------------------------------
# 一级（压制）：断 appops + 压桶 45，进程一个不杀。
#   应用还活着，只是系统不再让它随便占资源。
#
# 二级（升级）：压过之后连续 OBSERVE_ROUNDS 轮还检测到它在后台起进程，
#   或者桶被系统拉回来，才 am force-stop。
#
#   观察状态记在 $WORK/watching：包名 起始时间 累计轮数
#   一旦它安静下来（桶保持 45 且没有进程），计数清零，不再升级。
#
#   老版本是先 force-stop 再设桶，理由是"桶只对活着的应用生效"。
#   结果普通应用一进候选就被杀，桶只是杀完之后贴的标签，
#   根本没有"先待机看看"这一步。要的是减速，不是刹车。
#
# ------------------------------------------------------------
# 放行与回收
# ------------------------------------------------------------
# 在放音的应用（持有音频焦点或正在播）一律放行：appops 恢复 allow、
# 桶调到 active(10)，并记下时间戳。
#
# 放行后 IDLE_KILL 秒（默认 1800）没再放音，走 sweep 回收：
# 先压桶，不是直接杀。给一次"安静下来"的机会。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

_now=$(date +%s 2>/dev/null)

# ------------------------------------------------------------
# 配置
# ------------------------------------------------------------
# 放行后多久没再放音就回收（秒）
IDLE_KILL=${IDLE_KILL:-1800}
# 压过之后观察几轮才升级成杀
OBSERVE_ROUNDS=${OBSERVE_ROUNDS:-3}
# 数据新鲜度闸门（秒）
FRESH_APPS=${FRESH_APPS:-60}
FRESH_AUDIO=${FRESH_AUDIO:-20}
FRESH_FG=${FRESH_FG:-20}
FRESH_MG=${FRESH_MG:-15}
FRESH_DEAD=${FRESH_DEAD:-66}

# ------------------------------------------------------------
# 保护名单：这些连"放行倒计时"都不该有
# ------------------------------------------------------------
NEVER="com.android.systemui
com.android.phone
com.android.incallui
com.android.settings
com.android.bluetooth
com.android.nfc
com.android.keychain
com.google.android.gms
com.google.android.gsf
com.tencent.mm
com.tencent.mobileqq
com.eg.android.AlipayGphone
com.sohu.inputmethod.sogou
com.vivo.pushservice
com.omarea.vtools
me.piebridge.brevent
moe.shizuku.privileged.api
io.wallpaperengine.weclient
com.deepseek.chat
io.github.ccch1mneyyy.dsh_app
com.workbuddy2api.panel
com.tencent.workbuddy.app"

[ -n "${EXTRA_KEEP:-}" ] && NEVER="$NEVER
$(printf '%s' "$EXTRA_KEEP" | tr ',' '\n')"

# ------------------------------------------------------------
# 小工具
# ------------------------------------------------------------
is_pkg() {
  case "$1" in
    ''|*[!a-zA-Z0-9_.]*) return 1 ;;
    *..*) return 1 ;;
  esac
  return 0
}

in_never() {
  case "
$NEVER" in *"
$1"*) return 0 ;; esac
  return 1
}

# 系统应用和厂商应用一律不压。
#
# 老版本只有 memguard 有这个判断，press 没有 ——
# 结果 com.vivo.smartunlock 这种系统应用照样被压到 45 档、
# appops 被设成 ignore，然后它就连不上蓝牙设备了。
# 表现就是 iQOO 散热器连上 5 秒就断，游戏空间一直提示「退出」。
#
# vivo 的 smartunlock 管的是蓝牙配件连接，压它等于掐断散热器、
# 手环、车机这些外设的通信。这类应用不属于「后台偷跑」，是正经服务。
is_system() {
  case "$1" in
    com.android.*|android|android.*) return 0 ;;
    com.vivo.*|com.bbk.*|com.iqoo.*|com.mediatek.*) return 0 ;;
    com.google.android.*) return 0 ;;
    com.oplus.*|com.coloros.*|com.oppo.*) return 0 ;;
    com.miui.*|com.xiaomi.*) return 0 ;;
    com.huawei.*|com.hihonor.*) return 0 ;;
    com.samsung.*|com.sec.*) return 0 ;;
  esac
  return 1
}

in_list() {
  case ",$1," in *",$2,"*) return 0 ;; esac
  return 1
}

# 从 "pkg:b,pkg:b" 里取 pkg 的桶值
get_bucket() {
  printf '%s\n' "$1" | tr ',' '\n' | grep "^$2:" | head -1 | cut -d: -f2
}

# 进程数：按包名前缀数，不能用 uid
# adb shell 也挂在 App 的 uid 下，ps 里显示成 "adb"，
# 按 uid 数会把 adb 算进来，永远判"活着"。
proc_count() {
  ps -A -o NAME 2>/dev/null | awk -v p="$1" '
    NR>1 && (index($1, p) == 1) { c++ } END { print c+0 }'
}

# ------------------------------------------------------------
# 观察表：包名 起始时间 累计轮数
# ------------------------------------------------------------
watch_rounds() {
  awk -v p="$1" '$1==p {print $3; exit}' "$WORK/watching" 2>/dev/null
}

watch_set() {
  [ -f "$WORK/watching" ] || : > "$WORK/watching"
  grep -v "^$1 " "$WORK/watching" > "$WORK/watching.t" 2>/dev/null
  echo "$1 $3 $2" >> "$WORK/watching.t"
  mv -f "$WORK/watching.t" "$WORK/watching" 2>/dev/null
}

watch_del() {
  [ -s "$WORK/watching" ] || return 0
  grep -v "^$1 " "$WORK/watching" > "$WORK/watching.t" 2>/dev/null
  mv -f "$WORK/watching.t" "$WORK/watching" 2>/dev/null
}

# ------------------------------------------------------------
# 落一条「压过」记录：下次见到它就当达标，不再空转
# ------------------------------------------------------------
mark_pressed() {
  grep -q "^$1 " "$WORK/pressed" 2>/dev/null && {
    grep -v "^$1 " "$WORK/pressed" > "$WORK/pressed.t" 2>/dev/null
    mv -f "$WORK/pressed.t" "$WORK/pressed" 2>/dev/null
  }
  echo "$1 $(date +%s)" >> "$WORK/pressed" 2>/dev/null
}

# ------------------------------------------------------------
# 压制：压到 45 档，永久待机，不杀
# ------------------------------------------------------------
# 这一版把"观察后升级成杀"整个去掉了。
#
# 老逻辑是：压完之后数进程，进程数 > 0 就算"没安静"，累计 3 轮就 force-stop。
# 问题是快手、酷狗这种应用本来就有 3-6 个进程，压到 45 档并不会让进程消失 ——
# 桶限制的是它们的行为，不是进程本身。于是这个判断等于
# "只要它还活着就必杀"，压制变成了绕个圈子的杀。
#
# 现在的规矩只有一条：
#   压到 45 档就完事，进程一个不杀，永久待机。
#
# 什么时候才杀？内存紧张的时候，由 memguard 按点击频率挑人，
# 写进 VICTIMS，press 照着名单执行。平时不碰。
#
# 唯一会重新压的情况：桶被系统拉回来了（比如回到 20/30），
# 说明系统的省电策略把它放出来了，再压一次，仅此而已。
do_press() {
  _p=$1
  is_pkg "$_p" || return 1

  # 断后台能力
  for _op in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
    cmd appops set "$_p" "$_op" ignore >/dev/null 2>&1
  done

  # 压桶，一个进程不杀
  cmd activity set-standby-bucket --user 0 "$_p" restricted >/dev/null 2>&1
  _b=$(cmd activity get-standby-bucket "$_p" 2>/dev/null | head -1 | tr -d ' \r')

  _n=$(proc_count "$_p")
  is_num "$_n" || _n=0

  echo "$(date '+%H:%M:%S') 压  $_p  桶→${_b}  进程${_n}" >> "$WORK/press.log"

  mark_pressed "$_p"
  return 0
}

# ------------------------------------------------------------
# 杀：内存紧张时才用，真刀真枪释放内存
# ------------------------------------------------------------
# 和 do_press 的区别：
#   do_press  压桶 45，进程留着，不释放内存
#   do_kill   force-stop，进程没了，内存释放
#
# 平时只用 do_press。只有 memguard 在内存吃紧时点了名，
# 才轮到 do_kill —— 那是真的扛不住了，得腾地方。
do_kill() {
  _p=$1
  is_pkg "$_p" || return 1

  _n=$(proc_count "$_p")
  is_num "$_n" || _n=0

  am force-stop "$_p" >/dev/null 2>&1
  sleep 1

  # 顺手把桶也压死，免得它立刻又起来
  cmd activity set-standby-bucket --user 0 "$_p" restricted >/dev/null 2>&1
  _b=$(cmd activity get-standby-bucket "$_p" 2>/dev/null | head -1 | tr -d ' \r')

  echo "$(date '+%H:%M:%S') 杀  $_p  内存紧张  进程${_n}→0  桶→${_b}" >> "$WORK/press.log"

  mark_pressed "$_p"
  return 0
}

# ------------------------------------------------------------
# 放行：恢复后台 + 调到 active(10)，记时间戳
# ------------------------------------------------------------
do_release() {
  _p=$1
  is_pkg "$_p" || return 1

  for _op in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
    cmd appops set "$_p" "$_op" allow >/dev/null 2>&1
  done
  cmd activity set-standby-bucket --user 0 "$_p" active >/dev/null 2>&1

  [ -f "$WORK/released" ] || : > "$WORK/released"
  grep -v "^$_p " "$WORK/released" > "$WORK/released.t" 2>/dev/null
  echo "$_p $_now" >> "$WORK/released.t"
  mv -f "$WORK/released.t" "$WORK/released" 2>/dev/null

  _b=$(cmd activity get-standby-bucket "$_p" 2>/dev/null | head -1 | tr -d ' \r')
  echo "$(date '+%H:%M:%S') 放  $_p  桶→${_b}" >> "$WORK/press.log"
  return 0
}

# ------------------------------------------------------------
# 回收：放行后长时间没再放音 → 先压桶，不直接杀
# ------------------------------------------------------------
sweep() {
  [ -s "$WORK/released" ] || return 0
  while read -r _rp _rt; do
    [ -z "$_rp" ] && continue
    is_num "$_rt" || continue

    # 保护名单：直接摘出，不参与倒计时
    if in_never "$_rp"; then
      grep -v "^$_rp " "$WORK/released" > "$WORK/released.t" 2>/dev/null
      mv -f "$WORK/released.t" "$WORK/released" 2>/dev/null
      continue
    fi

    # 还在放音就跳过（do_release 会刷新时间戳）
    if in_list "$FOCUS" "$_rp" || in_list "$PLAYING" "$_rp"; then
      continue
    fi

    _ago=$((_now - _rt))
    [ "$_ago" -lt "$IDLE_KILL" ] && continue

    # 只压桶，不杀。真要杀由 memguard 在内存紧张时决定。
    do_press "$_rp"
    RECLAIM=$((RECLAIM + 1))
    echo "$(date '+%H:%M:%S') 收  $_rp  静音${_ago}秒" >> "$WORK/press.log"

    grep -v "^$_rp " "$WORK/released" > "$WORK/released.t" 2>/dev/null
    mv -f "$WORK/released.t" "$WORK/released" 2>/dev/null
  done < "$WORK/released"
  return 0
}

# ------------------------------------------------------------
# ① 取数
# ------------------------------------------------------------
take() {
  _apps_f=$WORK/apps.txt
  _audio_f=$WORK/audio.txt
  _fg_f=$WORK/foreground.txt
  _dead_f=$WORK/sleep_press.txt

  # 数据不新就不动手
  if data_stale "$_apps_f" "$FRESH_APPS"; then REASON="apps_stale"; return 4; fi
  if data_stale "$_audio_f" "$FRESH_AUDIO"; then REASON="audio_stale"; return 4; fi
  if data_stale "$_fg_f" "$FRESH_FG"; then REASON="fg_stale"; return 4; fi

  APPS=$(read_state "$_apps_f" APPS)
  BK=$(read_state "$_apps_f" BUCKETS)
  FOCUS=$(read_state "$_audio_f" FOCUS)
  PLAYING=$(read_state "$_audio_f" PLAYING)
  FG=$(read_state "$_fg_f" FG)
  VISIBLE=$(read_state "$_fg_f" VISIBLE)

  # 前台未知就别动 —— 不知道用户在看什么，宁可不动
  if [ -z "$FG" ]; then REASON="no_fg"; return 5; fi

  # 沉睡但卡在 30-44 的，合进候选
  # 这些应用进程已经被系统收回，不在 ps 里，
  # 但桶还卡在 40 上下，需要单独扫出来才能压到 45。
  DEAD_N=0
  if [ -s "$_dead_f" ] && ! data_stale "$_dead_f" "$FRESH_DEAD"; then
    _d=$(read_state "$_dead_f" DEAD)
    DEAD_N=$(read_state "$_dead_f" COUNT); is_num "$DEAD_N" || DEAD_N=0
    if [ -n "$_d" ]; then
      _dn=$(printf '%s\n' "$_d" | tr ',' '\n' | cut -d: -f1 | tr '\n' ',' | sed 's/,$//')
      APPS="${APPS},${_dn}"
      BK="${BK},${_d}"
    fi
  fi

  # 保护名单直接从候选里摘掉 —— 连裁决都不让它进
  _keep=""
  for _p in $(printf '%s\n' "$APPS" | tr ',' ' '); do
    [ -z "$_p" ] && continue
    in_never "$_p" && continue
    _keep="$_keep$_p,"
  done
  APPS=$(printf '%s' "$_keep" | sed 's/,$//')

  return 0
}

# ------------------------------------------------------------
# ② 定人
# ------------------------------------------------------------
set_limit() {
  TIER=0
  VICTIMS=""

  if ! data_stale "$WORK/memguard.txt" "$FRESH_MG"; then
    TIER=$(read_state "$WORK/memguard.txt" TIER)
    case "$TIER" in ''|*[!0-9]*) TIER=0 ;; esac
    VICTIMS=$(read_state "$WORK/memguard.txt" VICTIMS)
  fi

  TOTAL=$(printf '%s\n' "$APPS" | tr ',' '\n' | grep -c . 2>/dev/null)
  is_num "$TOTAL" || TOTAL=0

  if [ -n "$VICTIMS" ]; then
    # memguard 点好名了，照着名单来
    LIMIT=$(printf '%s\n' "$VICTIMS" | tr ',' '\n' | grep -c . 2>/dev/null)
    is_num "$LIMIT" || LIMIT=0
  else
    # 内存不紧，走常规流程：按档位定个上限
    case "$TIER" in
      1) LIMIT=2 ;;
      2) LIMIT=5 ;;
      3) LIMIT=$TOTAL ;;
      *) LIMIT=0 ;;
    esac
  fi
}

# ------------------------------------------------------------
# ③ 裁决
# ------------------------------------------------------------
run() {
  DONE=0
  REL=0
  RECLAIM=0
  LOG=""

  sweep

  [ "$LIMIT" -eq 0 ] && return 0

  # 模式一：内存吃紧，只处理 memguard 点的名单
  if [ -n "$VICTIMS" ]; then
    for _p in $(printf '%s\n' "$VICTIMS" | tr ',' ' '); do
      [ -z "$_p" ] && continue
      in_never "$_p" && continue
      is_system "$_p" && continue
      [ "$_p" = "$FG" ] && continue
      in_list "$VISIBLE" "$_p" && continue
      if in_list "$FOCUS" "$_p" || in_list "$PLAYING" "$_p"; then
        do_release "$_p"
        REL=$((REL + 1))
        LOG="$LOG$_p(放) "
        continue
      fi
      _f=$(awk -v p="$_p" '$1==p {print $2; exit}' "$WORK/freq.txt" 2>/dev/null)
      is_num "$_f" || _f=0
      # 内存吃紧点名的，走真杀，不是压桶
      do_kill "$_p"
      DONE=$((DONE + 1))
      LOG="$LOG$_p(杀·频${_f}) "
      [ "$DONE" -ge "$LIMIT" ] && break
    done
    return 0
  fi

  # 模式二：内存不紧，逐个裁决
  for _p in $(printf '%s\n' "$APPS" | tr ',' ' '); do
    [ -z "$_p" ] && continue

    # 保护名单
    in_never "$_p" && continue
    is_system "$_p" && continue

    # 在用：前台、可见
    [ "$_p" = "$FG" ] && continue
    in_list "$VISIBLE" "$_p" && continue

    # 在放音：持有焦点或正在播 → 不论桶在哪，一律放行
    # 这一段必须在桶判断之前，否则桶 45 的走不到这里
    if in_list "$FOCUS" "$_p" || in_list "$PLAYING" "$_p"; then
      do_release "$_p"
      REL=$((REL + 1))
      LOG="$LOG$_p(放) "
      continue
    fi

    # 待机桶裁决
    #   45 及以上  已经压到底了，不动
    #   31 - 44    该压的那批，压
    #   30 及以下  分两种：
    #              · 压过、桶停在 30   → 达标，跳过，别空转
    #              · 压过但桶被系统拉回 1-29 → 说明被放回来了，重新压
    # 先看缓存里的桶值，粗筛一遍省命令
    _b=$(get_bucket "$BK" "$_p")
    is_num "$_b" || continue
    [ "$_b" -ge 45 ] 2>/dev/null && continue

    if [ "$_b" -le 30 ] 2>/dev/null; then
      grep -q "^$_p " "$WORK/pressed" 2>/dev/null && continue
      [ "$_b" -eq 30 ] 2>/dev/null && continue
    fi

    # 动手前实时再查一次。缓存可能是几秒前的，这中间系统完全可能
    # 已经把桶推到 45 了 —— 那就白压一次，日志里出现重复的"压"。
    _b2=$(cmd activity get-standby-bucket "$_p" 2>/dev/null | head -1 | tr -d ' \r')
    is_num "$_b2" && [ "$_b2" -ge 45 ] 2>/dev/null && continue

    do_press "$_p"
    DONE=$((DONE + 1))
    LOG="$LOG$_p "
    [ "$DONE" -ge "$LIMIT" ] && break
  done

  return 0
}

# ------------------------------------------------------------
# ④ 落账
# ------------------------------------------------------------
save() {
  {
    echo "OK=1"
    echo "STAMP=$_now"
    echo "DONE=$DONE"
    echo "REL=$REL"
    echo "RECLAIM=$RECLAIM"
    echo "TIER=$TIER"
    echo "DEAD=$DEAD_N"
    echo "REASON=${REASON:-}"
    echo "TARGETS=$LOG"
  } | write_state "$WORK/press.txt"
}

# ------------------------------------------------------------
# 主流程
# ------------------------------------------------------------
DONE=0; REL=0; RECLAIM=0; LOG=""; TIER=0; DEAD_N=0; REASON=""; LIMIT=0; TOTAL=0
VICTIMS=""; APPS=""; BK=""; FOCUS=""; PLAYING=""; FG=""; VISIBLE=""

take
case $? in
  4) set_limit; save; exit 4 ;;
  5) set_limit; save; exit 5 ;;
esac

set_limit
run
save
exit 0
#【结束】

#【文件】modules/sender.sh
# ------------------------------------------------------------
#  模块·通知发送
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# v35 modules/sender.sh —— 发送器
# ============================================================
# 把各路数据拼成一条通知，推到通知栏给你看。
#
# 风格照你给的图：
#   标题    压制器 · 正常
#   每行 ▸ 开头
#   内存和 swap 带方块条
#   最后一行温度
#
# 缺哪路写"不可用"，绝不写一个看着正常的假值。
#
# 用法：
#   sh sender.sh push     推一次
#   sh sender.sh watch    循环推（每 2 秒）
#   sh sender.sh show     只打印不发
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

INTERVAL=${INTERVAL:-2}
TAG=${TAG:-dsh_v35}
ROUND_F=$WORK/round


# ---------- 包名翻译成中文 ----------
# 系统接口拿不到应用显示名（没有 aapt，dumpsys 里也没有 label 字段），
# 所以用内置对照表。查不到就显示包名本身，不显示"未知"——
# 至少还知道是谁，比一个问号有用。
#
# 想加自己的应用：编辑 $WORK/name_map，一行一条 pkg=名字，
# 优先级高于内置表。
appname() {
  _pkg=$1
  [ -z "$_pkg" ] && { echo "未知"; return; }

  # 用户自定义优先
  if [ -s "$WORK/name_map" ]; then
    _u=$(sed -n "s/^$_pkg=//p" "$WORK/name_map" 2>/dev/null | head -1)
    [ -n "$_u" ] && { echo "$_u"; return; }
  fi

  case "$_pkg" in
    com.smile.gifmaker)            echo "快手" ;;
    com.kuaishou.nebula)           echo "快手极速版" ;;
    com.ss.android.ugc.aweme)      echo "抖音" ;;
    com.ss.android.ugc.aweme.lite) echo "抖音极速版" ;;
    com.tencent.mm)                echo "微信" ;;
    com.tencent.mobileqq)          echo "QQ" ;;
    com.taobao.taobao)             echo "淘宝" ;;
    com.jingdong.app.mall)         echo "京东" ;;
    com.xingin.xhs)                echo "小红书" ;;
    tv.danmaku.bili)               echo "哔哩哔哩" ;;
    com.tencent.qqlive)            echo "腾讯视频" ;;
    com.qiyi.video)                echo "爱奇艺" ;;
    com.youku.phone)               echo "优酷" ;;
    com.kugou.android)             echo "酷狗音乐" ;;
    com.netease.cloudmusic)        echo "网易云音乐" ;;
    com.eg.android.AlipayGphone)   echo "支付宝" ;;
    com.sohu.inputmethod.sogou)    echo "搜狗输入法" ;;
    com.omarea.vtools)             echo "Scene" ;;
    me.piebridge.brevent)          echo "黑阈" ;;
    com.android.systemui)          echo "系统界面" ;;
    com.android.settings)          echo "设置" ;;
    com.tencent.tmgp.sgame)        echo "王者荣耀" ;;
    com.tencent.tmgp.pubgmhd)      echo "和平精英" ;;
    com.miHoYo.Yuanshen)           echo "原神" ;;
    io.wallpaperengine.weclient)   echo "壁纸引擎" ;;
    com.whatsapp)                  echo "WhatsApp" ;;
    com.instagram.android)         echo "Instagram" ;;
    com.android.chrome)            echo "Chrome" ;;
    com.microsoft.emmx)            echo "Edge" ;;
    com.baidu.searchbox)           echo "百度" ;;
    com.UCMobile)                  echo "UC浏览器" ;;
    com.quark.browser)             echo "夸克" ;;
    com.autonavi.minimap)          echo "高德地图" ;;
    com.baidu.BaiduMap)            echo "百度地图" ;;
    com.sankuai.meituan)           echo "美团" ;;
    com.dianping.v1)               echo "大众点评" ;;
    com.achievo.vipshop)           echo "唯品会" ;;
    com.zhihu.android)             echo "知乎" ;;
    com.douban.frodo)              echo "豆瓣" ;;
    com.netease.newsreader.activity) echo "网易新闻" ;;
    com.ss.android.article.news)   echo "今日头条" ;;
    com.phoenix.read)              echo "番茄小说" ;;
    com.qidian.QDReader)           echo "起点读书" ;;
    com.jifen.qukan)               echo "趣头条" ;;
    com.xunmeng.pinduoduo)         echo "拼多多" ;;
    com.taobao.idlefish)           echo "闲鱼" ;;
    com.alibaba.android.rimet)     echo "钉钉" ;;
    com.tencent.wework)            echo "企业微信" ;;
    com.tencent.weread)            echo "微信读书" ;;
    com.tencent.qqmusic)           echo "QQ音乐" ;;
    com.ting.mp3.android)          echo "喜马拉雅" ;;
    com.ss.android.ugc.live)       echo "抖音直播" ;;
    com.kuaishou.merchant)         echo "快手小店" ;;
    com.google.android.gms)        echo "Google服务" ;;
    *)
      # 没收录就显示包名，别显示"未知"——知道是谁比不知道好
      echo "$_pkg" ;;
  esac
}

# 方块条：10 格，满的打实心
bar() {
  _v=$1
  is_num "$_v" || { echo "▱▱▱▱▱▱▱▱▱▱"; return; }
  _f=$(( _v / 10 ))
  [ "$_f" -gt 10 ] && _f=10
  [ "$_f" -lt 0 ] && _f=0
  _i=0; _s=""
  while [ "$_i" -lt 10 ]; do
    if [ "$_i" -lt "$_f" ]; then _s="$_s▰"; else _s="$_s▱"; fi
    _i=$((_i + 1))
  done
  echo "$_s"
}

# 取某文件某字段，带"过期就算了"的判断
getfield() {
  _f=$1; _k=$2; _max=${3:-30}
  data_stale "$_f" "$_max" && { echo ""; return; }
  read_state "$_f" "$_k"
}

pack() {
  # ---- 内存 ----
  _mem=$(getfield "$WORK/mem.txt" MEM 20)
  _swap=$(getfield "$WORK/mem.txt" SWAP 20)
  if is_num "$_mem"; then
    _l1="▸ 内存 ${_mem} $(bar "$_mem")% swap ${_swap:-?} $(bar "$_swap")%"
  else
    _l1="▸ 内存 不可用"
  fi

  # ---- 前台 ----
  _fg=$(getfield "$WORK/foreground.txt" FG 20)
  if [ -n "$_fg" ]; then
    _l2="▸ 前台：$(appname "$_fg")"
  else
    _l2="▸ 前台：未知"
  fi

  # ---- 轮次 / 压制 / 通道 ----
  _round=$(cat "$ROUND_F" 2>/dev/null || echo 0)
  is_num "$_round" || _round=0
  _done=$(getfield "$WORK/press.txt" DONE 60)
  _game=$(getfield "$WORK/press.txt" GAME 60)
  if [ "$_game" = "1" ]; then
    _l3="▸ 第 ${_round} 轮 ｜ 游戏中让路 ｜ 通道 adb"
  else
    _l3="▸ 第 ${_round} 轮 ｜ 本轮压 ${_done:-0} 个 ｜ 通道 adb"
  fi

  # ---- 守护 ----
  _gt=$(getfield "$WORK/memguard.txt" TIER 30)
  _gw=$(getfield "$WORK/memguard.txt" WHY 30)
  _l4="▸ 内存守护：${_gw:-${_gt:-0}档}"

  # ---- 休眠 / 运行 ----
  _run=$(getfield "$WORK/apps.txt" COUNT 30)
  _slp=$(getfield "$WORK/sleep.txt" COUNT 60)
  _l5="▸ 运行 ${_run:-?} 个 ｜ 休眠 ${_slp:-?} 个"

  # ---- 温度 ----
  _cpu=$(getfield "$WORK/temp.txt" CPU 20)
  _gpu=$(getfield "$WORK/temp.txt" GPU 20)
  _skin=$(getfield "$WORK/temp.txt" SKIN 20)
  _bat=$(getfield "$WORK/temp.txt" BAT 20)
  if [ -n "$_cpu" ]; then
    _l6="▸ 温度 CPU ${_cpu}° GPU ${_gpu:--}° 表面 ${_skin:--}° 电池 ${_bat:--}°"
  else
    _l6="▸ 温度 不可用"
  fi

  # ---- 标题 ----
  _hot=$(getfield "$WORK/tempscript.txt" HOT 20)
  if [ "$_hot" = "1" ]; then
    _title="压制器 · 过热让路"
  elif [ "$_game" = "1" ]; then
    _title="压制器 · 游戏中让路"
  elif [ "${_gt:-0}" -ge 2 ] 2>/dev/null; then
    _title="压制器 · 内存吃紧"
  else
    _title="压制器 · 正常"
  fi

  _body="$_l1
$_l2
$_l3
$_l4
$_l5
$_l6"
}

show() {
  pack
  echo "$_title"
  echo "$_body"
}

# 上次推出去的内容，用来判断"变没变"
LAST_BODY_F=$WORK/.last_body

push() {
  pack

  # 内容跟上次一样就不重推。
  # 每 2 秒无条件 post 一次的话，通知栏会一直闪，
  # 而且真正有变化的那一次反而看不出来 —— 淹没在重复推送里。
  _sig="$_title|$_body"
  _prev=$(cat "$LAST_BODY_F" 2>/dev/null)
  if [ "$_sig" = "$_prev" ]; then
    return 0
  fi

  # 轮次只算「真的推出去的那一次」，
  # 放在这里而不是开头，静置时轮次才不会空涨、变化时又跳一大截。
  _r=$(cat "$ROUND_F" 2>/dev/null || echo 0)
  is_num "$_r" || _r=0
  echo $((_r + 1)) > "$ROUND_F" 2>/dev/null

  cmd notification post -S bigtext -t "$_title" "$TAG" "$_body" >/dev/null 2>&1
  printf '%s' "$_sig" > "$LAST_BODY_F" 2>/dev/null
}

case "${1:-push}" in
  show)  show ;;
  push)  push ;;
  watch)
    while :; do
      push
      sleep "$INTERVAL"
    done ;;
  *)     echo "用法：$0 {show|push|watch}" ;;
esac
#【结束】

#【文件】bin/start.sh
# ------------------------------------------------------------
#  启动器
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# v35 bin/start.sh —— 启动器
# ============================================================
# 按顺序把九个部分拉起来：
#   中转站 → 各探头 → 各脚本 → 发送器
#
# 每条线都是单次运行的短进程，外面套一个循环。
# 这样某一条挂了不会带崩别的，主控看到它数据不更新就知道它掉线了。
#
# 用法：
#   sh start.sh          启动全部
#   sh start.sh stop     全部停止
#   sh start.sh status   看状态
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
BASE=$DIR/..
[ -d "$BASE/probes" ] || BASE=$DIR
LIB=$BASE/lib
[ -d "$LIB" ] || LIB=$BASE
. "$LIB/common.sh"

PROBES=$BASE/probes
MODULES=$BASE/modules
BIN=$BASE/bin
[ -d "$PROBES" ] || PROBES=$BASE
[ -d "$MODULES" ] || MODULES=$BASE

# 各条线的节奏（秒）
IV_FG=2
IV_TEMP=2
IV_MEM=3
IV_APPS=5
IV_TS=3
IV_MG=5
IV_PRESS=20
IV_PDDK=8    # 专杀跟探头错开
IV_DSH=3     # DSH 探头跑最勤
IV_DSHG=4    # 护命紧随其后

launch() {
  _name=$1
  _script=$2
  _iv=$3
  setsid sh -c "while :; do sh '$_script' >/dev/null 2>&1; sleep $_iv; done" \
    </dev/null >/dev/null 2>&1 &
  echo "启动 $_name"
}

# 只跑一次，不套 while。给那些自己内部就有循环的脚本用 ——
# daemon.sh 自己 while 到底，外面再套一层就变成两份调度器。
single() {
  _name=$1
  _script=$2
  setsid sh "$_script" </dev/null >/dev/null 2>&1 &
  echo "启动 $_name"
}

cmd_start() {
  # 先清掉可能残留的旧进程，避免叠起来跑成两套
  cmd_stop >/dev/null 2>&1
  sleep 1

  # 一个调度器管全部。五个常驻循环合成一个拍子循环，
  # 采集/护命/判定/执行/发送 全在里面按拍子错开跑。
  #
  # daemon.sh 内部自带 while，所以这里用 single 而不是 launch ——
  # launch 外面会再套一层 while，两层循环叠着跑等于开了两份调度器。
  single 调度器 "$MODULES/daemon.sh"

  # 等第一轮数据落盘
  sleep 5

  # 看门狗：调度器挂了就拉起来。
  # watchdog.sh 本身只跑一次（看一眼、不在就拉、然后退出），
  # 靠这里的 while 循环保证每 10 秒执行一次。
  launch 看门狗 "$MODULES/watchdog.sh" 10

  echo "全部启动完成"
  echo "常驻进程：2（调度器 + 看门狗）"
}

cmd_stop() {
  # 先停看门狗，不然它会把调度器又拉起来
  pkill -f "watchdog.sh" 2>/dev/null
  sleep 1
  pkill -f "daemon.sh" 2>/dev/null
  for _s in probe_loop probe_fg probe_temp probe_mem probe_apps tempscript memguard press sender decide enforce pdd_killer dsh_guard; do
    pkill -f "$_s.sh" 2>/dev/null
  done
  echo "已停止"
}

# ------------------------------------------------------------
#  自检：逐个检查，缺了就补
# ------------------------------------------------------------
# status 只报告，看到 ⚠ 也不管。doctor 不一样 —— 它补。
#
# 检查三件事：
#   1. 外层循环在不在（进程）
#   2. 数据新不新（时间戳）
#   3. 缺的补起来
#
# 返回码：0 全部正常，1 补过东西，2 补不起来
cmd_doctor() {
  _now=$(date +%s 2>/dev/null)
  is_num "$_now" || _now=0

  _rows="统一采集|probe_loop.sh|foreground.txt|10|$PROBES/probe_loop.sh|2
温度脚本|tempscript.sh|tempscript.txt|15|$MODULES/tempscript.sh|$IV_TS
内存守护|memguard.sh|memguard.txt|20|$MODULES/memguard.sh|$IV_MG
DSH护命|dsh_guard.sh|dsh_guard.txt|15|$MODULES/dsh_guard.sh|$IV_DSHG
拼多多专杀|pdd_killer.sh|pdd_kill.txt|20|$MODULES/pdd_killer.sh|$IV_PDDK
压制脚本|press.sh|press.txt|60|$MODULES/press.sh|$IV_PRESS
发送器|sender.sh|.last_body|10|$MODULES/sender.sh|2"

  echo "模块       进程  数据      动作"
  # while 在管道子 shell 里跑，计数传不出来，用文件记
  echo 0 > "$WORK/.doctor.bad" 2>/dev/null

  echo "$_rows" | while IFS='|' read -r _n _f _d _lim _sc _iv; do
    [ -n "$_n" ] || continue

    # 进程检查：找外层循环
    _pid=$(ps -A -o PID,ARGS 2>/dev/null \
           | grep "while :" \
           | grep -F "/$_f'" \
           | grep -v grep \
           | head -1 \
           | awk '{print $1}')
    [ -n "$_pid" ] || _pid="--"

    # 数据检查
    _stamp=0
    if [ -s "$WORK/$_d" ]; then
      _stamp=$(read_state "$WORK/$_d" STAMP)
      is_num "$_stamp" || _stamp=$(stat -c %Y "$WORK/$_d" 2>/dev/null)
    fi
    is_num "$_stamp" || _stamp=0
    _age=999999
    [ "$_stamp" -gt 0 ] && _age=$(( _now - _stamp ))
    [ "$_age" -lt 0 ] && _age=0

    _act=""
    _bad=$(cat "$WORK/.doctor.bad" 2>/dev/null | tr -d ' \r\n')
    is_num "$_bad" || _bad=0
    if [ "$_pid" = "--" ]; then
      # 进程没了 → 补
      launch "$_n" "$_sc" "$_iv" >/dev/null 2>&1
      _act="补起"
      echo $((_bad + 1)) > "$WORK/.doctor.bad" 2>/dev/null
    elif [ "$_age" -gt "$_lim" ]; then
      # 进程在但数据不更新 → 可能是卡住，先记下不杀
      _act="数据停 ${_age}s"
      echo $((_bad + 1)) > "$WORK/.doctor.bad" 2>/dev/null
    fi

    if [ "$_age" -le "$_lim" ] && [ "$_pid" != "--" ]; then
      _age_txt="${_age}s"
    else
      _age_txt="${_age}s ⚠"
    fi
    printf '%-10s %-5s %-9s %s\n' "$_n" "$_pid" "$_age_txt" "$_act"
  done

  _bad=$(cat "$WORK/.doctor.bad" 2>/dev/null | tr -d ' \r\n')
  is_num "$_bad" || _bad=0
  rm -f "$WORK/.doctor.bad" 2>/dev/null

  echo
  if [ "$_bad" -eq 0 ]; then
    echo "*所有模块探头质检成功( ﹡ˆoˆ﹡ )*"
  else
    echo "有 ${_bad} 项没通过，标「补起」的等几秒再看 status。"
  fi
  return 0
}

cmd_status() {
  _now=$(date +%s 2>/dev/null)
  is_num "$_now" || _now=0

  echo "模块       进程  数据"

  # 名字|脚本|数据文件|判定秒数
  _rows="前台探头|probe_fg.sh|foreground.txt|10
温度探头|probe_temp.sh|temp.txt|10
内存探头|probe_mem.sh|mem.txt|15
应用探头|probe_apps.sh|apps.txt|20
温度脚本|tempscript.sh|tempscript.txt|15
内存守护|memguard.sh|memguard.txt|20
压制脚本|press.sh|press.txt|60
发送器|sender.sh|.last_body|10"

  echo "$_rows" | while IFS='|' read -r _n _f _d _lim; do
    [ -n "$_n" ] || continue
    _pid=""
    # 只认「sh -c while :; ... <脚本>」这种外层循环，避开 ps 自身/status 自匹配。
    # 锚点是 /probes/ 或 /modules/ 这段相对路径，不绑 BASE 目录名 ——
    # V36_BASE 被覆盖成任意目录名时照样认得出。
    _c=$(ps -A -o PID,ARGS 2>/dev/null \
         | grep "while :" \
         | grep -E "/(probes|modules|bin)/..?/?$_f['\" ]" \
         | grep -v grep \
         | head -1)
    if [ -z "$_c" ]; then
      _c=$(ps -A -o PID,ARGS 2>/dev/null \
           | grep "while :" \
           | grep -F "/$_f'" \
           | grep -v grep \
           | head -1)
    fi
    if [ -n "$_c" ]; then
      _pid=$(echo "$_c" | awk '{print $1}')
    fi
    [ -n "$_pid" ] || _pid="--"

    _stamp=""
    if [ -s "$WORK/$_d" ]; then
      _stamp=$(read_state "$WORK/$_d" STAMP)
      # 没有 STAMP 字段的（如 .last_body），退回用文件修改时间
      is_num "$_stamp" || _stamp=""
      if [ -z "$_stamp" ]; then
        _stamp=$(stat -c %Y "$WORK/$_d" 2>/dev/null)
      fi
    fi
    is_num "$_stamp" || _stamp=0
    if [ "$_stamp" -le 0 ]; then
      _age_txt="无数据"
    else
      _age=$(( _now - _stamp ))
      if [ "$_age" -lt 0 ]; then _age=0; fi
      if [ "$_age" -le "$_lim" ]; then
        _age_txt="${_age}s 前"
      else
        _age_txt="${_age}s 前 ⚠"
      fi
    fi
    printf '%-10s %-5s %s\n' "$_n" "$_pid" "$_age_txt"
  done
}

case "${1:-start}" in
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  status) cmd_status ;;
  doctor) cmd_doctor ;;
  *)      echo "用法：$0 {start|stop|status|doctor}" ;;
esac
#【结束】


