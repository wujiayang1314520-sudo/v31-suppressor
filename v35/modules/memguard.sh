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
. "$LIB/auth.sh"

auth_submit memguard || { echo "ERR=token" >&2; exit 2; }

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
if [ -s "$STATE_F" ]; then
  HITS=$(read_state "$STATE_F" HITS); is_num "$HITS" || HITS=0
  LAST=$(read_state "$STATE_F" LAST); is_num "$LAST" || LAST=0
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

  # 只有"真动过手"才看冷却。
  # LAST=0 表示从来没执行过 —— 这时候不该显示冷却，
  # 之前写成"LAST>0 才判断"，但 LAST 初值是 0，
  # 另一路又被启动时间污染过，结果一上来就显示冷却中。
  if [ "$LAST" -gt 0 ] 2>/dev/null; then
    _since=$((_now - LAST))
    if [ "$_since" -lt "$COOLDOWN" ] 2>/dev/null; then
      WHY="冷却中 ${_since}/${COOLDOWN}s"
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
