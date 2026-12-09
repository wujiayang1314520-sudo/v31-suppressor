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

case "$TIER" in
  0) _limit=0 ;;
  1) _limit=2 ;;
  2) _limit=5 ;;
  3) _limit=99 ;;
  *) _limit=0 ;;
esac

if [ "$_limit" -eq 0 ]; then
  {
    echo "OK=1"
    echo "STAMP=$_now"
    echo "DONE=0"
    echo "GAME=0"
    echo "TIER=0"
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
  echo "TARGETS=$_log"
} | write_state "$WORK/press.txt"
