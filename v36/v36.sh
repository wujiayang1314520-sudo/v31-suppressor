#!/system/bin/sh
# ============================================================
#  压制器 v36 —— 单文件联邦版
#
#  用法：sh v36.sh start | stop | status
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

VERSION="v36"

# ---- 3. 必检文件清单，解压后逐个核 ----
_NEED="lib/common.sh probes/probe_fg.sh probes/probe_temp.sh probes/probe_mem.sh probes/probe_apps.sh modules/tempscript.sh modules/memguard.sh modules/press.sh modules/sender.sh bin/start.sh"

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
  *)
    echo "用法: sh $SELF start|stop|status"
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
#  模块·内存守护
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# v35 modules/memguard.sh —— 内存守护
# ============================================================
# 跟"内存探头"的区别：
#   探头   只报数字（占用多少、swap 多少）
#   本脚本 决定"现在该不该动手、动到什么程度"
#
# 三条规则：
#   1. 不吃紧就不动（0 档）
#   2. 连续吃紧才升级 —— 单次波动不算事
#   3. 动手后冷却一段时间，别一分钟内反复清同一批
#
# 输出：
#   TIER    本轮决定的档位（0 不动 / 1轻 / 2中 / 3全）
#   MEM SWAP 当时的实际值
#   WHY     原因
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"


# 档位阈值
T1=${T1:-65}
T2=${T2:-75}
T3=${T3:-85}
SWAP_HIGH=${SWAP_HIGH:-82}
SWAP_GAP=${SWAP_GAP:-10}
# 连续几次吃紧才动手
SUSTAIN=${SUSTAIN:-2}
# 动手后冷却秒数
COOLDOWN=${COOLDOWN:-120}
MAX_AGE=${MAX_AGE:-20}

STATE_F=$WORK/memguard.state
_now=$(date +%s 2>/dev/null)

# 读上次的状态（连续次数、上次动手时间）
HITS=0
LAST=0
PREV_TIER=0
if [ -s "$STATE_F" ]; then
  HITS=$(read_state "$STATE_F" HITS); is_num "$HITS" || HITS=0
  LAST=$(read_state "$STATE_F" LAST); is_num "$LAST" || LAST=0
  PREV_TIER=$(read_state "$STATE_F" TIER); is_num "$PREV_TIER" || PREV_TIER=0
fi

_mf=$WORK/mem.txt

save_state() {
  {
    echo "HITS=$HITS"
    echo "LAST=$LAST"
    echo "TIER=$TIER"
    echo "STAMP=$_now"
  } | write_state "$STATE_F"
}

# 数据不可用：不动，档位归零
if data_stale "$_mf" "$MAX_AGE"; then
  TIER=0; HITS=0
  save_state
  exit 0
fi

_ok=$(read_state "$_mf" OK)
[ "$_ok" = "1" ] || { TIER=0; HITS=0; save_state; exit 0; }

_mem=$(read_state "$_mf" MEM)
_swap=$(read_state "$_mf" SWAP)
is_num "$_mem" || { TIER=0; save_state; exit 0; }
is_num "$_swap" || _swap=-1

# ---------- 算档位 ----------
_t=0
[ "$_mem" -ge "$T1" ] 2>/dev/null && _t=1
[ "$_mem" -ge "$T2" ] 2>/dev/null && _t=2
[ "$_mem" -ge "$T3" ] 2>/dev/null && _t=3

# swap 提档：只提一次，不叠加
_up=0
if [ "$_swap" -ge 0 ] 2>/dev/null; then
  [ $(( _swap - _mem )) -ge "$SWAP_GAP" ] 2>/dev/null && _up=1
  [ "$_swap" -ge "$SWAP_HIGH" ] 2>/dev/null && _up=1
fi
if [ "$_up" = "1" ] && [ "$_t" -lt 3 ]; then
  _t=$((_t + 1))
fi

# ---------- 守护判断 ----------
TIER=0
WHY=""

if [ "$_t" -eq 0 ]; then
  # 不吃紧：计数清零，不进冷却判断
  HITS=0
  WHY="内存 ${_mem}% 不吃紧"
else
  HITS=$((HITS + 1))

  # 冷却只用来挡「同一档位连续反复动手」，不能挡第一次提档。
  # 老版本一提档就把 LAST 写成当前时间，紧接着自己判冷却是 0 秒，
  # 结果 120 秒里一直报「冷却中」、档位归 0，press 永远等不到活。
  # 现在改成：只有「同上一次同一个档位」才受冷却约束；
  # 档位一旦变化（0→1、1→2、2→3），说明压力真的上去了，立刻放行。
  if [ "$LAST" -gt 0 ] 2>/dev/null && [ "$PREV_TIER" = "$_t" ] 2>/dev/null; then
    _since=$((_now - LAST))
    if [ "$_since" -lt "$COOLDOWN" ] 2>/dev/null; then
      WHY="同档冷却中 ${_since}/${COOLDOWN}s"
      save_state
      {
        echo "OK=1"; echo "STAMP=$_now"; echo "TIER=0"
        echo "MEM=$_mem"; echo "SWAP=$_swap"; echo "WHY=$WHY"
      } | write_state "$WORK/memguard.txt"
      exit 0
    fi
  fi

  # 连续够了才动手
  if [ "$HITS" -ge "$SUSTAIN" ]; then
    TIER=$_t
    LAST=$_now
    HITS=0
    WHY="内存 ${_mem}% swap ${_swap}% 执行 ${TIER} 档"
  else
    WHY="内存 ${_mem}% ${HITS}/${SUSTAIN} 次"
  fi
fi

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "TIER=$TIER"
  echo "MEM=$_mem"
  echo "SWAP=$_swap"
  echo "WHY=$WHY"
} | write_state "$WORK/memguard.txt"

save_state
#【结束】

#【文件】modules/press.sh
# ------------------------------------------------------------
#  模块·压制执行
# ------------------------------------------------------------
#!/system/bin/sh
# ============================================================
# v35 modules/press.sh —— 压制脚本
# ============================================================
# 唯一会真正动别家应用的地方。所以保护层最多。
#
# 执行前的五道检查，任何一道不过就不动手：
#   1. 包名长得像包名（挡异常内容）
#   2. 保护名单齐不齐（uidmap + protected）
#   3. 这个应用在不在保护名单里（同 uid 也算）
#   4. 是不是前台 / 可见 / 有音频焦点
#   5. 待机桶在不在 30-44 这段（低于30不该动，45以上已经压到底）
#
# 只压后台，绝不动 START_FOREGROUND。
# appops 一次带两个 op 只生效第一个（真机实测），所以必须拆开设。
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"

# ---------- 永不动名单 ----------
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
io.wallpaperengine.weclient"

[ -n "${EXTRA_KEEP:-}" ] && NEVER="$NEVER
$(printf '%s' "$EXTRA_KEEP" | tr ',' '\n')"

# ---------- 准备名单 ----------
prepare() {
  [ -s "$WORK/uidmap" ] || return 1

  if [ ! -s "$WORK/protected" ]; then
    : > "$WORK/protected.t"
    # 用 grep 按行尾匹配，不用 awk -v 传包名 ——
    # 包名里带点，awk 的字符串比较在某些玩具版 awk 上会出错。
    # grep " 包名$" 更直接，也快。
    while IFS= read -r _p; do
      [ -z "$_p" ] && continue
      _u=$(grep " $_p\$" "$WORK/uidmap" 2>/dev/null | head -1 | awk '{print $1}')
      is_num "$_u" && echo "$_u" >> "$WORK/protected.t"
    done << NEVEREOF
$NEVER
NEVEREOF
    sort -u "$WORK/protected.t" -o "$WORK/protected.t" 2>/dev/null
    mv -f "$WORK/protected.t" "$WORK/protected" 2>/dev/null
  fi
  [ -s "$WORK/protected" ]
}

# ---------- 压一个应用 ----------
press_one() {
  _p=$1

  # 包名必须长得像包名才许往下走。
  # 加引号挡得住空格切分，挡不住 $(...) 命令替换 ——
  # 万一 apps.txt 被塞进奇怪内容，这里先把闸关上。
  case "$_p" in
    ''|*[!a-zA-Z0-9_.]*) return 1 ;;
    *..*) return 1 ;;
  esac

  # uidmap 格式是「uid 包名」：第1列 uid、第2列包名。
  # 按包名反查 uid，必须比第2列、取第1列。
  _uid=$(awk -v p="$_p" '$2==p {print $1; exit}' "$WORK/uidmap" 2>/dev/null)
  is_num "$_uid" || return 1

  # 与受保护包同 uid 的一律不动
  grep -qx "$_uid" "$WORK/protected" 2>/dev/null && return 1

  # 只压后台：两个 op 分开设，各自回读
  for _op in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
    cmd appops set "$_p" "$_op" ignore >/dev/null 2>&1
    _got=$(cmd appops get "$_p" "$_op" 2>/dev/null | head -1 | tr -d ' \r')
    case "$_got" in *ignore*) : ;; *) echo "警告 $_p:$_op 没设进去" >> "$WORK/press.log" ;; esac
  done
  cmd activity set-standby-bucket --user 0 "$_p" restricted >/dev/null 2>&1

  _before=$(ps -A -o UID,STAT,NAME 2>/dev/null | awk -v u="$_uid" '$1==u' | wc -l)
  if [ "$_before" -eq 0 ]; then
    echo "$(date '+%H:%M') $_p 没在跑，只压待机" >> "$WORK/press.log"
    return 0
  fi

  am force-stop "$_p" >/dev/null 2>&1
  sleep 2
  _after=$(ps -A -o UID,STAT,NAME 2>/dev/null | awk -v u="$_uid" '$1==u' | wc -l)
  echo "$(date '+%H:%M') $_p 清完 $_before→$_after" >> "$WORK/press.log"
  return 0
}

# ---------- 主流程 ----------
prepare || { echo "ERR=nolist" >&2; exit 3; }

_now=$(date +%s 2>/dev/null)
_apps_f=$WORK/apps.txt
_audio_f=$WORK/audio.txt

# 数据必须是新的，拿旧的去杀等于按过期情报动手
data_stale "$_apps_f" 60 && { echo "ERR=stale" >&2; exit 4; }

_apk=$(read_state "$_apps_f" APPS)
_bk=$(read_state "$_apps_f" BUCKETS)

# 沉睡待压名单：进程已经没了、但待机桶还停在 30-44 的应用。
# 这批才是真正该压的对象 —— 在跑的 30-44 很少，休眠的才多。
# 合并进候选集和桶表，后面循环一视同仁。
_dead_f=$WORK/sleep_press.txt
_dead_n=0
if [ -s "$_dead_f" ] && ! data_stale "$_dead_f" 66; then
  _dead=$(read_state "$_dead_f" DEAD)
  _dead_n=$(read_state "$_dead_f" COUNT); is_num "$_dead_n" || _dead_n=0
  if [ -n "$_dead" ]; then
    _apk="$_apk,$(echo "$_dead" | tr ',' '\n' | cut -d: -f1 | tr '\n' ',' | sed 's/,$//')"
    _apk=$(echo "$_apk" | sed 's/^,//; s/,,*/,/g; s/,$//')
    _bk="$_bk,$_dead"
    _bk=$(echo "$_bk" | sed 's/^,//; s/,$//')
  fi
fi
_focus=$(read_state "$_audio_f" FOCUS)
_playing=$(read_state "$_audio_f" PLAYING)

# 前台和可见集合 —— 这两个是最要紧的，
# 漏了它们就会把用户正在用的应用当后台杀掉。
# 重写这一版时就是漏在这里：只查了音频，没查前台。
_fg_f=$WORK/foreground.txt
FG=$(read_state "$_fg_f" FG)
VISIBLE=$(read_state "$_fg_f" VISIBLE)

# 前台数据取不到就别压了。
# 不知道谁在前台的时候动手，等于闭眼开枪。
if [ -z "$FG" ]; then
  echo "ERR=no_foreground" >&2
  exit 5
fi

# ---------- 游戏让路 ----------
# 游戏在前台时整轮不压。
#
# 为什么：游戏对后台敏感度最高。清理动作本身（force-stop、
# 改待机桶）会占 CPU 和 IO，帧率立刻掉。
# 而且游戏往往自己就管内存，我们再插一脚只会打架。
#
# 怎么识别：包名按常见游戏命名规律匹配。
# 不追求全覆盖 —— 漏判的顶多是多压了一轮，误判才是问题。
_in_game=0
case "$FG" in
  com.tencent.tmgp.*|com.tencent.tmgp) _in_game=1 ;;
  com.netease.*|com.miHoYo.*|com.hypergryph.*) _in_game=1 ;;
  com.mojang.*|com.roblox.*|com.supercell.*) _in_game=1 ;;
  com.ea.*|com.gameloft.*|com.epicgames.*) _in_game=1 ;;
  *.game|*.game.*|*games*|*Game*) _in_game=1 ;;
esac

if [ "$_in_game" = "1" ]; then
  {
    echo "OK=1"
    echo "STAMP=$(date +%s 2>/dev/null)"
    echo "DONE=0"
    echo "GAME=1"
    echo "TARGETS="
  } | write_state "$WORK/press.txt"
  exit 0
fi

# ---------- 读内存守护的档位 ----------
# 这是关键：档位该由 memguard 定，不该由 press 自己算。
# 原来 press 完全不管档位，只要待机桶在 30-44 这段就压，
# 一次能压好几个，跟内存紧不紧没关系 —— 那台决策引擎等于白跑。
#
# 现在 press 只认 memguard 给出的 TIER：
#   0 档 → 一个都不压
#   1 档 → 最多 2 个
#   2 档 → 最多 5 个
#   3 档 → 不限
_mg=$WORK/memguard.txt
TIER=0
# memguard 5 秒一轮，超过 15 秒没更新就说明决策引擎停摆了。
# 这时绝不能沿用文件里残留的 TIER（比如 3），否则会一直惯性压下去。
if data_stale "$_mg" 15; then
  TIER=0
elif [ -s "$_mg" ]; then
  TIER=$(read_state "$_mg" TIER)
  case "$TIER" in ''|*[!0-9]*) TIER=0 ;; esac
fi

# 候选集总数，供 3 档的「不限」用
_total=$(echo "$_apk" | tr ',' '\n' | grep -c . 2>/dev/null)
is_num "$_total" || _total=0

case "$TIER" in
  0) _limit=0 ;;
  1) _limit=2 ;;
  2) _limit=5 ;;
  3) _limit=$_total ;;   # 「不限」= 候选集总数
  *) _limit=0 ;;
esac

if [ "$_limit" -eq 0 ]; then
  {
    echo "OK=1"
    echo "STAMP=$_now"
    echo "DONE=0"
    echo "GAME=0"
    echo "TIER=0"
    echo "DEAD=$_dead_n"
    echo "TARGETS="
  } | write_state "$WORK/press.txt"
  exit 0
fi

_done=0
_log=""

for _p in $(echo "$_apk" | tr ',' ' '); do
  [ -z "$_p" ] && continue

  # 待机桶：只有 30-44 该动
  _b=$(echo "$_bk" | tr ',' '\n' | grep "^$_p:" | head -1 | cut -d: -f2)
  if is_num "$_b"; then
    [ "$_b" -lt 30 ] 2>/dev/null && continue
    [ "$_b" -ge 45 ] 2>/dev/null && continue
  else
    continue
  fi

  # 前台应用一律不碰 —— 这是用户正在看的，杀了就是眼前一黑
  [ "$_p" = "$FG" ] && continue

  # 可见的一律不碰 —— 分屏、悬浮窗里的也算
  case ",$VISIBLE," in *",$_p,"*) continue ;; esac

  # 有音频活动的一律不碰
  case ",$_focus," in *",$_p,"*) continue ;; esac
  case ",$_playing," in *",$_p,"*) continue ;; esac

  press_one "$_p"
  _done=$((_done + 1))
  _log="$_log$_p "
  [ "$_done" -ge "$_limit" ] && break
done

{
  echo "OK=1"
  echo "STAMP=$_now"
  echo "DONE=$_done"
  echo "GAME=0"
  echo "TIER=$TIER"
  echo "DEAD=$_dead_n"
  echo "TARGETS=$_log"
} | write_state "$WORK/press.txt"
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

launch() {
  _name=$1
  _script=$2
  _iv=$3
  setsid sh -c "while :; do sh '$_script' >/dev/null 2>&1; sleep $_iv; done" \
    </dev/null >/dev/null 2>&1 &
  echo "启动 $_name"
}

cmd_start() {
  # 2. 探头
  launch 前台探头 "$PROBES/probe_fg.sh"     "$IV_FG"
  launch 温度探头 "$PROBES/probe_temp.sh"   "$IV_TEMP"
  launch 内存探头 "$PROBES/probe_mem.sh"    "$IV_MEM"
  launch 应用探头 "$PROBES/probe_apps.sh"   "$IV_APPS"

  # 等第一轮数据落盘，后面的脚本才有东西可读
  sleep 4

  # 3. 脚本
  launch 温度脚本 "$MODULES/tempscript.sh"  "$IV_TS"
  launch 内存守护 "$MODULES/memguard.sh"    "$IV_MG"
  launch 压制脚本 "$MODULES/press.sh"       "$IV_PRESS"

  # 4. 发送器
  launch 发送器 "$MODULES/sender.sh" 2
  echo "全部启动完成"
}

cmd_stop() {
  for _s in probe_fg probe_temp probe_mem probe_apps tempscript memguard press sender; do
    pkill -f "$_s.sh" 2>/dev/null
  done
  echo "已停止"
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
  *)      echo "用法：$0 {start|stop|status}" ;;
esac
#【结束】

