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
. "$LIB/auth.sh"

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
  # 1. 中转站：先建令牌
  sh "$BIN/hub.sh" init >/dev/null 2>&1
  echo "中转站已就绪"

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
  pkill -f 'hub.sh' 2>/dev/null
  echo "已停止"
}

cmd_status() {
  sh "$BIN/hub.sh" status
}

case "${1:-start}" in
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  status) cmd_status ;;
  *)      echo "用法：$0 {start|stop|status}" ;;
esac
