#!/system/bin/sh
# ============================================================
# v35 lib/auth.sh —— 九密钥认证
# ============================================================
# 九个令牌，各管一块，互不通用：
#   1 温度探头    2 内存探头    3 应用探头
#   4 音频探头    5 压制脚本    6 温度脚本
#   7 内存守护    8 发送器      9 备用
#
# 令牌是 32 位随机 hex，明文存在中转站，权限 600。
# 模块启动时交出自己那份，中转站比对，对上才放行。
#
# 明文是设计如此：这是对称共享密钥。
# 要挡的是"别的脚本随便接进来"，不是"读得懂代码的人"。
# ============================================================

WORK=${PROBE_WORK:-/data/local/tmp/probe_work}
AUTH_DIR=$WORK/auth
TOKENS=$AUTH_DIR/tokens
GRANTS=$AUTH_DIR/grants

# 编号 → 模块名
tok_name() {
  case "$1" in
    1) echo temp ;;   2) echo mem ;;    3) echo apps ;;
    4) echo audio ;;  5) echo press ;;  6) echo tempscript ;;
    7) echo memguard ;; 8) echo sender ;; 9) echo spare ;;
    *) echo "" ;;
  esac
}

# 模块名 → 编号
name_tok() {
  case "$1" in
    temp) echo 1 ;;        mem) echo 2 ;;       apps) echo 3 ;;
    audio) echo 4 ;;       press) echo 5 ;;     tempscript) echo 6 ;;
    fg) echo 9 ;;
    memguard) echo 7 ;;    sender) echo 8 ;;    spare) echo 9 ;;
    *) echo "" ;;
  esac
}

# ---------- 生成九个令牌 ----------
auth_init() {
  mkdir -p "$AUTH_DIR" 2>/dev/null
  chmod 700 "$AUTH_DIR" 2>/dev/null
  if [ ! -s "$TOKENS" ]; then
    : > "$TOKENS.t"
    _i=1
    while [ "$_i" -le 9 ]; do
      echo "$_i=$(head -c 24 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | cut -d' ' -f1)" >> "$TOKENS.t"
      _i=$((_i + 1))
    done
    mv -f "$TOKENS.t" "$TOKENS" 2>/dev/null
    chmod 600 "$TOKENS" 2>/dev/null
  fi
  [ -f "$GRANTS" ] || : > "$GRANTS" 2>/dev/null
  chmod 600 "$GRANTS" 2>/dev/null
  [ -s "$TOKENS" ]
}

# ---------- 取明文 ----------
auth_expected() {
  sed -n "s/^$1=//p" "$TOKENS" 2>/dev/null | head -1
}

# ---------- 取模块自己的令牌 ----------
auth_my_token() {
  _n=$(name_tok "$1")
  [ -n "$_n" ] || return 1
  auth_expected "$_n"
}

# ---------- 提交令牌 ----------
auth_submit() {
  _mod=$1
  _tok=$(auth_my_token "$_mod")
  [ -n "$_tok" ] || return 1
  mkdir -p "$AUTH_DIR/inbox" 2>/dev/null
  chmod 700 "$AUTH_DIR/inbox" 2>/dev/null
  {
    echo "MODULE=$_mod"
    echo "TOKEN=$_tok"
    echo "PID=$$"
    echo "STAMP=$(date +%s 2>/dev/null)"
  } > "$AUTH_DIR/inbox/$_mod.t" 2>/dev/null \
    && mv -f "$AUTH_DIR/inbox/$_mod.t" "$AUTH_DIR/inbox/$_mod" 2>/dev/null
  chmod 600 "$AUTH_DIR/inbox/$_mod" 2>/dev/null
  return 0
}

# ---------- 验提交 ----------
auth_verify() {
  _mod=$1
  _f=$AUTH_DIR/inbox/$_mod
  [ -s "$_f" ] || return 1

  _m=$(sed -n 's/^MODULE=//p' "$_f" 2>/dev/null | head -1)
  _t=$(sed -n 's/^TOKEN=//p' "$_f" 2>/dev/null | head -1)
  _pid=$(sed -n 's/^PID=//p' "$_f" 2>/dev/null | head -1)
  _ts=$(sed -n 's/^STAMP=//p' "$_f" 2>/dev/null | head -1)

  [ "$_m" = "$_mod" ] || return 1
  _n=$(name_tok "$_mod")
  [ -n "$_n" ] || return 1
  _want=$(auth_expected "$_n")
  [ -n "$_want" ] || return 1
  [ "$_t" = "$_want" ] || return 1

  _tmp=$GRANTS.t
  grep -v "^$_mod " "$GRANTS" > "$_tmp" 2>/dev/null
  printf '%s %s %s\n' "$_mod" "$_pid" "$_ts" >> "$_tmp" 2>/dev/null
  mv -f "$_tmp" "$GRANTS" 2>/dev/null
  chmod 600 "$GRANTS" 2>/dev/null
  return 0
}

# ---------- 放行是否有效 ----------
# 判据是数据还在不在更新，不是进程存活。
# 探头是单次运行，pid 天然很快就没了；数据停了才是真停了。
auth_allowed() {
  _mod=$1
  grep -q "^$_mod " "$GRANTS" 2>/dev/null || return 1

  case "$_mod" in
    apps)   _df=$WORK/apps.txt ;;
    press)  _df=$WORK/press.txt ;;
    sender) return 0 ;;
    spare)  return 0 ;;
    *)      _df=$WORK/$_mod.txt ;;
  esac
  [ -f "$_df" ] || return 1

  _mt=$(stat -c %Y "$_df" 2>/dev/null)
  case "$_mt" in ''|*[!0-9]*) return 1 ;; esac
  _now=$(date +%s 2>/dev/null)
  case "$_now" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( _now - _mt )) -le "${AUTH_STALE:-20}" ]
}
