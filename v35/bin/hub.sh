#!/system/bin/sh
# ============================================================
# v35 bin/hub.sh —— 中转站
# ============================================================
# 持有九个令牌的明文，负责：
#   1. 生成 / 保管九个令牌
#   2. 验证各模块交上来的令牌
#   3. 维护放行表
#   4. 热插拔：模块停了，放行自动失效；重连必须重新交令牌
#
# 用法：
#   sh hub.sh init      初始化（生成九密钥）
#   sh hub.sh verify    验一遍收件箱
#   sh hub.sh status    看放行状态
#   sh hub.sh tokens    打印九个令牌明文（调试用）
#   sh hub.sh watch     持续值守
# ============================================================

DIR=$(dirname "$0" 2>/dev/null)
[ -n "$DIR" ] || DIR=/data/local/tmp
LIB=$DIR/../lib
[ -d "$LIB" ] || LIB=$DIR
. "$LIB/common.sh"
. "$LIB/auth.sh"

ALL_MODULES="temp mem apps audio fg press tempscript memguard sender spare"

cmd_init() {
  auth_init || { echo "初始化失败"; return 1; }
  echo "中转站已初始化：$AUTH_DIR"
  echo "九个令牌已就位（权限 600）"
}

cmd_tokens() {
  _i=1
  while [ "$_i" -le 9 ]; do
    printf '%-2s %-12s %s\n' "$_i" "$(tok_name $_i)" "$(auth_expected $_i)"
    _i=$((_i + 1))
  done
}

cmd_verify() {
  _n=0
  for _m in $ALL_MODULES; do
    [ -s "$AUTH_DIR/inbox/$_m" ] || continue
    _n=$((_n + 1))
    if auth_verify "$_m"; then
      echo "通过：$_m"
    else
      echo "拒绝：$_m"
    fi
  done
  [ "$_n" -eq 0 ] && echo "没有待验的提交"
}

cmd_status() {
  echo "=== 放行状态 ==="
  for _m in $ALL_MODULES; do
    if auth_allowed "$_m"; then
      echo "  $_m: 活动中"
    elif grep -q "^$_m " "$GRANTS" 2>/dev/null; then
      echo "  $_m: 已放行但数据停更"
    else
      echo "  $_m: 未放行"
    fi
  done
}

cmd_watch() {
  echo "中转站值守中（每 2 秒验一次）"
  # 记住上一轮各模块的状态，只在变化时打日志。
  # 探头每轮都重新提交、每次都验证通过 —— 这是对的设计（热插拔要求重新认证），
  # 但每次都打一行"放行 xx"会把日志淹掉，真正需要注意的"被拒绝"反而看不见。
  _prev=""
  while :; do
    _cur=""
    for _m in $ALL_MODULES; do
      [ -s "$AUTH_DIR/inbox/$_m" ] || continue
      if auth_verify "$_m"; then
        _cur="$_cur $_m:ok"
      else
        _cur="$_cur $_m:no"
        echo "$(date '+%H:%M:%S') ⚠ 拒绝 $_m"
      fi
      rm -f "$AUTH_DIR/inbox/$_m" 2>/dev/null
    done

    # 跟上一轮比，新出现的才算数
    for _s in $_cur; do
      case " $_prev " in
        *" $_s "*) : ;;
        *) case "$_s" in
             *:ok) echo "$(date '+%H:%M:%S') 放行 ${_s%:ok}" ;;
           esac ;;
      esac
    done
    _prev=$_cur
    sleep 2
  done
}

case "${1:-status}" in
  init)   cmd_init ;;
  verify) cmd_verify ;;
  status) cmd_status ;;
  tokens) cmd_tokens ;;
  watch)  cmd_watch ;;
  *)      echo "用法：$0 {init|verify|status|tokens|watch}" ;;
esac
