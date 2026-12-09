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
