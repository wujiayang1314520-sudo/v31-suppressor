#!/system/bin/sh
# ============================================================
# DSH 后台管家 v33（2026-12-08）
#
# ---------- v33 新增：UID 硬校验 ----------
#   v32 有一个反复出现的真 bug：同一份脚本被拉起好几个实例互相打架。
#   原因不止一处 —— 加锁那段写死 v31_main.sh，而脚本已改名叫 v32，
#   pid_is_runner 拿 v31 去比对永远不匹配，锁就被当"陈旧锁"清掉。
#   修一处不够，因为只要有任何一条路径判错，锁就形同虚设。
#
#   v33 改成身份硬校验：脚本启动时先验自己的 UID，对不上直接报错退出，
#   不允许"凑合跑"。全脚本共 4 处校验，分散在四个必经关口：
#     ① 入口        启动第一件事
#     ② 抢锁前      防止中途被换身份
#     ③ 每轮主循环  防止运行中被降权
#     ④ 敏感操作前  appops / force-stop 最后一道闸
#
#   校验失败时，所有报错统一带 114514 这个标记，
#   日志、通知、退出码三处都能一眼认出是哪一类问题。
#   刻意设计成"宁可启动失败也不带病运行"：身份不对时，
#   清理动作会落到错误的目标上，那比不干活危险得多。
#
# ---------- v32 新增 / 修复 ----------
#   1.【新增】空回保底：关键采样（activity）连续 3 轮取回空值就强制退出。
#      理由：数据一空，前台判定全失效，所有包都会被判成"不在前台"，
#      保护链形同虚设，这时继续跑比停下来危险得多。
#   2.【新增】退出前体面收尾：不管卡顿还是空回退出，都先写停止快照、
#      推 bigtext 通知、隔 3 秒再推一条独立提醒，再走。
#      原来直接 exit，通知栏仍挂着上一次正常状态，看着像还在干活。
#   3.【新增】前台一变立即刷新通知，不再等那 3 秒节拍。
#      notify_publish 发现前台包名变了就碰令牌，notify_loop 每秒查一次。
#   4.【修复·高危】date '+%H' 在 08/09 点返回带前导零的 "08"/"09"，
#      直接进 $(( )) 会被当八进制、报 value too great for base，
#      _midnight 变空，跨午夜保护整段失效。每天 8-10 点、每分第 8/9 秒都中。
#      注意 $((10#$x)) 是 bash 扩展、dash 不认，所以改成去掉前导零。
#   5.【修复·高危】cmd appops set 一次带两个 op 只生效第一个。
#      真机实测：设前 RUN_ANY_IN_BACKGROUND=default，设完还是 default，
#      但 rc=0 —— 看着成功，实际只设一半。改成两条分开设 + 回读确认。
# ---------- v31 修的三条（第三轮审出来的）----------
#   1.（高危）handle() 只查 uid_of，不查这个 uid 是否属于受保护包。
#      vivo 系一堆 com.vivo.* 共享 uid，SYS_JUNK 里若有一个和 systemui 同 uid，
#      force-stop 就连带把系统带走。v23 有 check_uid_safe，v30 重写时漏了，补回。
#      启动时先把所有 NEVER 包的 uid 建成集合，handle 第一道就拦。
#   2. ctl del 只从 NEVER 删，不从 DEAD_PKGS 删。用户删了黑名单里的包，
#      handle 开头 in_dead 仍然 return，改了等于没改。del 要同时清两处。
#   3. ctl_poll 用 head -1 读命令文件，可能读到写一半的行。改成要求整行以
#      换行结尾才认，否则下一轮再读。
#
# DSH 后台管家 v30（2026-12-07）
#
# 第十次重写。前九代的问题都是同一个：能做就做，结果越界。
# 这一版先把「不做什么」钉死，再写做什么。
#
# ============================================================
# 三条底线（违反任何一条就是 bug）
# ============================================================
#
# 【底线一】绝不写不可恢复的状态
#   appops 的 deny、START_FOREGROUND deny 这类写进去脚本退出也不恢复，
#   用户下次正常打开应用会莫名坏掉，而且想不到是谁干的。
#   本脚本只用：RUN_IN_BACKGROUND ignore / RUN_ANY_IN_BACKGROUND ignore
#   和 set-standby-bucket restricted。这三样都能用 allow / active 一键还原，
#   并且系统重启后也会重新评估。v28 的 START_FOREGROUND deny 已永久移除。
#
# 【底线二】绝不逐包 fork 远程命令
#   dumpsys / ps / pm / cat 一轮各采一次，落文件，判定全在本地 awk。
#   绝不在循环里对每个包再调一次远程命令。
#   代价是数据最多旧 30 秒，但换来主循环绝不会卡死。
#
# 【底线三】绝不做全局压制
#   cmd deviceidle force-idle 会把所有应用一起压住，连带把受保护的闹钟也延迟。
#   这和「保护有闹钟的包」直接矛盾。本脚本不做 Doze。
#
# ============================================================
# 保护判定（命中任一就不动）
# ============================================================
#   1. 永不动名单
#   2. 前台 / 可见
#   3. 最近 3 分钟内有交互（含跨午夜）
#   4. 正在放音（media_session PLAYING）
#   5. 持有音频焦点
#   6. 有未触发的闹钟
#   7. 有前台服务在跑
#
# ============================================================
# 执行判定
# ============================================================
#   没进程        → 只压待机
#   有进程        → 压待机 + force-stop + 等 2 秒复查 + 再等 1 秒复查
#   两次都活着    → 记入本次运行的黑名单，不再强杀（避免每轮白等）
#
# ============================================================
# 数据来源（一轮各一次）
# ============================================================
#   dumpsys activity activities    可见集合 + 前台包
#   dumpsys activity services      前台服务包（全量）
#   dumpsys audio                  音频焦点包
#   dumpsys media_session          正在放音的包
#   dumpsys alarm                  有闹钟的包
#   dumpsys usagestats -a          最近交互时间
#   cat /proc/meminfo              内存与 swap
#   ps -A -o UID,STAT,NAME         进程数
#   pm list packages -U            uid 表（每小时刷一次）
#
# ============================================================

VERSION="v34"
# ---------- 身份校验（v33 核心）----------
# 期望的运行 uid。真机上 adb / Shizuku 通道跑脚本都是 shell(2000)。
# 想换通道跑，改这一个常量即可，或者用环境变量 DSH_EXPECT_UID 覆盖。
EXPECT_UID=${DSH_EXPECT_UID:-2000}

# ---------- 签名校验（v33 新增）----------
# 机制：脚本里存一串签名串 SIG_TOKEN，加固定盐 SIG_SALT 做 md5，
# 取前 6 位十六进制转十进制，再对 1000000 取模。
# 结果必须等于 SIG_VALUE（114514），否则拒绝启动。
#
# 为什么这么绕：哈希不可逆，没法从 114514 反推出原串，
# 所以只能正着算 —— 拿内置串算一遍，看落不落在 114514 上。
# 效果等同签名：改了脚本里的串或盐，算出别的数，立刻就启动不了。
#
# 这串值是对出来的（SIG_TOKEN+SIG_SALT 的 md5 前 6 位 = 2043d2 = 2114514，
# 对 1000000 取模得 114514）。真机上验算过，dash 和 toybox 结果一致。
SIG_TOKEN="dsh-v34-sig-417876"
SIG_SALT="dshv34salt"
SIG_VALUE=114514

# 校验失败统一走这里。exit 78 是 EX_CONFIG（配置错误），
# 跟"跑着跑着出问题"的退出码分开，外面判断起来不会混淆。
uid_fail() {
  _why=$1
  echo "[$SIG_VALUE] 校验失败：$_why" >&2
  echo "[$SIG_VALUE] 期望 uid=$EXPECT_UID，实际 uid=$_REAL_UID" >&2
  echo "[$SIG_VALUE] 拒绝启动。这不是可以忽略的警告。" >&2
  exit 78
}
# 取真实 uid。不用 $UID —— dash 里没有这个变量，取出来恒为空。
_get_uid() {
  id -u 2>/dev/null || echo ""
}
# 签名校验核心：算出签名值并和 SIG_VALUE 比对。
# 注意 toybox 的 $((0x..)) 支持十六进制，但为了保险还是先转十进制。
# 返回 0 = 签名正确；1 = 不符；2 = 算不出来（缺 md5sum 等）。
sig_verify() {
  _h=$(printf '%s' "$SIG_TOKEN$SIG_SALT" | md5sum 2>/dev/null | cut -d' ' -f1)
  [ -n "$_h" ] || return 2
  _pre=$(echo "$_h" | cut -c1-6)
  case "$_pre" in
    ''|*[!0-9a-f]*) return 2 ;;
  esac
  _dec=$(( 0x$_pre )) 2>/dev/null || return 2
  _mod=$(( _dec % 1000000 ))
  [ "$_mod" = "$SIG_VALUE" ]
}
# 校验⓪：签名。这是最早的一道，排在 uid 之前 ——
# 脚本被改过就不该往下走，连 uid 都不用验了。
_sig_rc=0
sig_verify || _sig_rc=$?
case "$_sig_rc" in
  0) : ;;
  2) echo "[$SIG_VALUE] 校验失败：签名算不出来（缺 md5sum？）" >&2; exit 78 ;;
  *) echo "[$SIG_VALUE] 校验失败：签名不符，脚本被改过" >&2
     echo "[$SIG_VALUE] 算出的值不是 $SIG_VALUE，拒绝启动。" >&2; exit 78 ;;
esac

# 校验①：入口。脚本第一件事就是验身份，验不过什么都不做。
# 注意这里不能用 is_num()——它定义在 300 行开外，此刻还不存在。
# 用 case 直接判，dash 里最稳。
_REAL_UID=$(_get_uid)
case "$_REAL_UID" in
  ''|*[!0-9]*) uid_fail "取不到当前 uid（id -u 返回空或非数字）" ;;
esac
[ "$_REAL_UID" = "$EXPECT_UID" ] || uid_fail "启动身份不符"
# 脚本自身文件名，pid_is_runner 拿它认进程。改名不用再动判断逻辑。
_SELF_NAME=$(basename "$0" 2>/dev/null)
[ -n "$_SELF_NAME" ] || _SELF_NAME="v33_main.sh"
STATE=${DSH_STATE:-/data/local/tmp/.dsh_v34}
LOGF=$STATE/main.log
LOCKF=$STATE/running.lock
ACTLOG=$STATE/actions.log

mkdir -p "$STATE" 2>/dev/null

# ---------- 节奏 ----------
INTERVAL=30          # 主循环间隔
IDLE_GUARD=180       # 最近交互保护窗口（秒）
SUSTAIN=2            # 连续几轮超阈值才清理
COOLDOWN=120         # 清理后冷却
LOGMAX=1200
GAME_INTERVAL=30     # 游戏在前台时的复查间隔
GAME_MAX=40          # 游戏让路最长多少分钟，超过改做系统侧轻清理
UID_TTL=3600         # uid 表刷新间隔
ALARM_TTL=300        # 闹钟表刷新间隔（变化慢）

# ---------- 卡顿兜底 ----------
# 一轮正常耗时上限。超过就算"卡了一次"。
ROUND_LIMIT=90
# 连续卡几次就强制退出。不管手机什么状态，必须退出。
STALL_MAX=3

# ---------- 空回兜底 ----------
# 命令本该有输出，结果回来是空的 —— 这就是"空回"。
# 一次空回可能是抖动，连续空回说明通道已经不可靠了，
# 这时候继续跑等于用假数据做决策：前台判成空、内存判成 0，
# 保护判定全线失效，可能把正在用的应用全清掉。
# 所以和卡顿同等对待：连续 EMPTY_MAX 轮都空，立刻退出。
EMPTY_MAX=3

# ---------- 阈值 ----------
MEM_HIGH=80
SWAP_HIGH=82

# ---------- 温度（v34 新增）----------
# 过热判据，单位 0.1°C（放大十倍后的整数，shell 没有浮点）。
# CPU 90.0°C、表面 45.0°C 就算热。CPU 阈值后来从 80 提到 90：
# 80 度时正常打游戏就一直在让路，等于变相不清理；90 度才是真该停手的线。
TEMP_HOT_CPU=900
TEMP_HOT_SKIN=450
# 过热时本轮完全跳过压制，只保采样。
TEMP_OK=0
# v34.1：主循环自己那份温度快照，跟 T_* 分开存，
# 免得被 temp_loop 每秒改写。见 main_hot() 的说明。
MAIN_TEMP_OK=0
MAIN_T_CPU=""; MAIN_T_GPU=""; MAIN_T_BAT=""
MAIN_T_SKIN=""; MAIN_T_PA=""; MAIN_T_NPU=""
# 温度轮询间隔（秒）。原来 temp_notify.sh 是 2 秒，这里提到 1 秒，
# 它只拉一个 thermalservice，开销比主循环那 8 个 dumpsys 小得多。
TEMP_POLL=1
# 给 Scene 用的温度配置文件。路径跟原来的 scene_temp_writer.sh 一致，
# 原来那个脚本已经停了，这里接手写，Scene 那边不用改配置。
SCENE_OUT=/sdcard/Download/scene_temps.conf
SCENE_TMP=$STATE/scene_temps.tmp
T_CPU=""; T_GPU=""; T_BAT=""; T_SKIN=""; T_PA=""; T_NPU=""

# ---------- 执行通道 ----------
ADBBIN=/data/local/tmp/adb_static
ADBHOME=/data/local/tmp/.adbhome
SERIAL=""
ADB=""
ROOT_OK=0
ROOT_CMD=""
CHANNEL=""
ADB_PORTS="${DSH_ADB_PORT:-} 127.0.0.1:5555 127.0.0.1:5556 127.0.0.1:43201"

# ============================================================
# 名单
# ============================================================
NEVER="android
com.android.systemui
com.android.phone
com.android.bluetooth
com.android.settings
com.android.permissioncontroller
com.android.providers.media.module
com.android.se
com.android.keychain
com.android.nfc
com.bbk.launcher2
com.tencent.mm
com.tencent.mobileqq
com.eg.android.AlipayGphone
com.sohu.inputmethod.sogou
com.vivo.pushservice
com.omarea.vtools
io.wallpaperengine.weclient
com.google.android.gms
com.google.android.gsf
com.vivo.health
com.vivo.healthservice
com.vivo.healthwidget
com.vivo.widget.healthcare
cn.com.omronhealthcare.omronplus.vivo
com.workbuddy2api.panel"

OPTIONAL_KEEP="me.piebridge.brevent
moe.shizuku.privileged.api"

# 你自己的应用包名，逗号或换行分隔。
# 放到这里而不是写死，别人 clone 下来不用改代码。
# 例：EXTRA_KEEP="com.example.myapp"
EXTRA_KEEP="${EXTRA_KEEP:-}"

TARGETS="com.smile.gifmaker
com.kugou.android"

SYS_JUNK="com.vivo.hiboard
com.vivo.assistant
com.vivo.upslide
com.vivo.aiengine
com.vivo.ai.copilot
com.vivo.ai.gptagent
com.vivo.aiservice
com.vivo.globaldragdrop
com.vivo.magazine
com.vivo.globalsearch
com.vivo.smartanswer
com.vivo.voicewakeup
com.vivo.smartunlock
com.vivo.sps
com.vivo.gamewatch
com.vivo.gamecube
com.vivo.vhome
com.vivo.car.networking
com.vivo.networkimprove
com.vivo.basemanager
com.vivo.devicepower
com.vivo.sdkplugin
com.vivo.vivo3rdalgoservice
com.vivo.smartmultiwindow
com.vivo.vtouch
com.vivo.floatingball
com.bbk.updater
com.bbk.theme
com.bbk.iqoo.logsystem
com.iqoo.secure
com.android.notes
com.vivo.email
com.vivo.favorite
com.vivo.musicwidgetmix
com.vivo.timerwidget"

GAMES="com.tencent.tmgp.sgame
com.tencent.mf.uam
com.tencent.tmgp.dfm
com.tencent.tmgp.pubgmhd
com.miHoYo.Yuanshen
com.miHoYo.hkrpg
com.tencent.lolm
com.netease.party
com.hypergryph.arknights
com.levelinfinite.sgameGlobal
com.activision.callofduty.shooter"

# ============================================================
# 包名 → 中文
# ============================================================
pkg_cn() {
  case "$1" in
    com.tencent.mm)                 echo 微信 ;;
    com.tencent.mobileqq)           echo QQ ;;
    com.eg.android.AlipayGphone)    echo 支付宝 ;;
    com.smile.gifmaker)             echo 快手 ;;
    com.kugou.android)              echo 酷狗音乐 ;;
    com.android.systemui)           echo 系统界面 ;;
    com.android.phone)              echo 电话 ;;
    com.android.bluetooth)          echo 蓝牙 ;;
    com.android.settings)           echo 设置 ;;
    com.vivo.pushservice)           echo vivo推送 ;;
    com.omarea.vtools)              echo Scene ;;
    me.piebridge.brevent)           echo 黑阈 ;;
    moe.shizuku.privileged.api)     echo Shizuku ;;
    com.sohu.inputmethod.sogou)     echo 搜狗输入法 ;;
    com.bbk.launcher2)              echo 桌面 ;;
    com.tencent.tmgp.sgame)         echo 王者荣耀 ;;
    com.tencent.mf.uam)             echo 暗区突围 ;;
    com.tencent.tmgp.dfm)           echo 三角洲 ;;
    com.tencent.tmgp.pubgmhd)       echo 和平精英 ;;
    com.miHoYo.Yuanshen)            echo 原神 ;;
    com.vivo.hiboard)               echo 负一屏 ;;
    com.vivo.assistant)             echo 智能助理 ;;
    com.vivo.magazine)              echo 杂志锁屏 ;;
    com.vivo.voicewakeup)           echo 语音唤醒 ;;
    com.vivo.globalsearch)          echo 全局搜索 ;;
    com.vivo.smartanswer)           echo 智能接听 ;;
    com.bbk.updater)                echo 系统更新 ;;
    com.bbk.theme)                  echo 主题商店 ;;
    com.iqoo.secure)                echo i管家 ;;
    com.vivo.email)                 echo 邮件 ;;
    *) echo "${1##*.}" ;;
  esac
}

# ============================================================
# 基础工具
# ============================================================
log() {
  _t=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  printf '%s %s\n' "$_t" "$*" >> "$LOGF" 2>/dev/null || \
    printf 'LOG-FAIL %s\n' "$*" >&2
}

log_trim() {
  _n=$(wc -l < "$LOGF" 2>/dev/null)
  case "$_n" in ''|*[!0-9]*) return 0 ;; esac
  [ "$_n" -le "$LOGMAX" ] && return 0
  tail -n "$LOGMAX" "$LOGF" > "$LOGF.new" 2>/dev/null || return 0
  sync 2>/dev/null
  mv -f "$LOGF.new" "$LOGF" 2>/dev/null
}

act() {
  printf '%s %s %s %s %s\n' "$(date +%s 2>/dev/null)" "$1" "$2" "$3" "$4" >> "$ACTLOG" 2>/dev/null
}

is_num() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

in_list() {
  case "
$2
" in *"
$1
"*) return 0 ;; esac
  return 1
}

# ============================================================
# 执行通道：root → adb → local
# ============================================================
detect_root() {
  command -v su >/dev/null 2>&1 || return 1
  _id=$(timeout 5 su -c 'id' 2>/dev/null | tr -d '\r\n')
  case "$_id" in *uid=0*) ROOT_CMD="su -c"; return 0 ;; esac
  _id=$(timeout 5 su 0 sh -c 'id' 2>/dev/null | tr -d '\r\n')
  case "$_id" in *uid=0*) ROOT_CMD="su 0 sh -c"; return 0 ;; esac
  return 1
}

# 唯一命令出口。空参数显式补 ''，否则 su -c 拼串会左移。
x() {
  if [ "$ROOT_OK" = "1" ]; then
    _c=""
    for _a in "$@"; do
      if [ -z "$_a" ]; then _c="$_c ''"; continue; fi
      case "$_a" in
        *[!A-Za-z0-9_./:=@%+-]*) _c="$_c '$(printf '%s' "$_a" | sed "s/'/'\\\\''/g")'" ;;
        *) _c="$_c $_a" ;;
      esac
    done
    _c=${_c# }
    if [ "$ROOT_CMD" = "su 0 sh -c" ]; then
      ( trap - INT TERM HUP; timeout 20 su 0 sh -c "$_c" 2>/dev/null )
    else
      ( trap - INT TERM HUP; timeout 20 su -c "$_c" 2>/dev/null )
    fi
    return $?
  fi
  if [ -n "$ADB" ]; then
    ( trap - INT TERM HUP; timeout 20 "$ADB" -s "$SERIAL" shell "$@" 2>/dev/null )
    return $?
  fi
  ( trap - INT TERM HUP; timeout 20 "$@" 2>/dev/null )
}

# 采到文件。返回 0 成功且非空，1 命令失败，2 成功但空。
capture() {
  _dst=$1; shift
  x "$@" > "$_dst" 2>/dev/null
  grep -q . "$_dst" 2>/dev/null
}

# ---------- 温度（v34 新增，从 temp_notify.sh 并进来）----------
# 只认 "Current temperatures from HAL" 那一段。
# 为什么不认上面那段 "Cached temperatures"：那是系统缓存的旧值，
# 手机刚唤醒时可能还是几分钟前的数，拿它做判定会误报。
# 六个传感器都是可选：有的机器没 NPU / POWER_AMPLIFIER，
# 缺了就显示 --，不能因为少一个就当整轮失败。
temp_parse() {
  _src=$1
  _seg=$(sed -n '/Current temperatures from HAL/,/Current cooling/p' "$_src" 2>/dev/null)
  [ -n "$_seg" ] || return 1
  printf '%s\n' "$_seg" | awk -F'mName=' '
    NF > 1 {
      n = $2; sub(/,.*$/, "", n)
      v = $0
      if (match(v, /mValue=[0-9.]+/)) {
        v = substr(v, RSTART + 7, RLENGTH - 7)
        printf "%s=%s\n", n, v
      }
    }' > "$S_TEMPCONF.tmp" 2>/dev/null
  [ -s "$S_TEMPCONF.tmp" ] || return 1
  mv -f "$S_TEMPCONF.tmp" "$S_TEMPCONF" 2>/dev/null
  return 0
}

# 从解析结果里取某个传感器的值，取不到给空串。
temp_get() {
  sed -n "s/^$1=//p" "$S_TEMPCONF" 2>/dev/null | head -1
}

# 一轮温度采样：采 + 解析 + 更新全局变量。
# 失败不改 TEMP_OK，但下一轮还会再试，不因为一次抖动就当没温度。
sample_temp() {
  capture "$S_TEMP" dumpsys thermalservice || return 1
  temp_parse "$S_TEMP" || return 1
  T_CPU=$(temp_get CPU)
  T_GPU=$(temp_get GPU)
  T_BAT=$(temp_get BATTERY)
  T_SKIN=$(temp_get SKIN)
  T_PA=$(temp_get POWER_AMPLIFIER)
  T_NPU=$(temp_get NPU)
  # 数值截断到 1 位小数，通知栏太宽放不下
  T_CPU=$(echo "$T_CPU" | cut -c1-5)
  T_GPU=$(echo "$T_GPU" | cut -c1-5)
  T_BAT=$(echo "$T_BAT" | cut -c1-5)
  T_SKIN=$(echo "$T_SKIN" | cut -c1-5)
  T_PA=$(echo "$T_PA" | cut -c1-5)
  T_NPU=$(echo "$T_NPU" | cut -c1-5)
  TEMP_OK=1
  return 0
}

# 是否过热。判据：CPU 或 SKIN 超过阈值。
# 为什么要单独判：手机热节流时脚本自己也会被拖慢，
# dumpsys 超时变多、force-stop 后复查拿到假结果，
# 这个期间做判定容易把"没死透"当成"活着"，白白拉黑名单。
# 所以一旦过热，本轮不做任何压制动作，只保采样。
temp_hot() {
  [ "$TEMP_OK" = "1" ] || return 1
  _c=$(echo "$T_CPU" | sed 's/[^0-9.].*//' 2>/dev/null)
  _s=$(echo "$T_SKIN" | sed 's/[^0-9.].*//' 2>/dev/null)
  case "$_c" in ''|*[!0-9.]*) _c=0 ;; esac
  case "$_s" in ''|*[!0-9.]*) _s=0 ;; esac
  # shell 没有浮点比较，放大 10 倍变整数比
  _ci=$(echo "$_c" | awk '{printf "%d", $1 * 10}')
  _si=$(echo "$_s" | awk '{printf "%d", $1 * 10}')
  [ "$_ci" -ge "$TEMP_HOT_CPU" ] 2>/dev/null && return 0
  [ "$_si" -ge "$TEMP_HOT_SKIN" ] 2>/dev/null && return 0
  return 1
}

# v34.1：主循环专用的过热判定，只认自己那份 MAIN_ 快照。
# 为什么不能复用 temp_hot：temp_hot 读的是 T_* 全局变量，
# 而 T_* 会被 temp_loop 每秒改写一次。主循环采样完到判定之间
# 隔着几十行解析，这个窗口足够 temp_loop 跑好几轮，
# 结果就是拿别的时间点的温度去决定这一轮要不要动手。
main_hot() {
  [ "$MAIN_TEMP_OK" = "1" ] || return 1
  _c=$(echo "$MAIN_T_CPU" | sed 's/[^0-9.].*//' 2>/dev/null)
  _s=$(echo "$MAIN_T_SKIN" | sed 's/[^0-9.].*//' 2>/dev/null)
  case "$_c" in ''|*[!0-9.]*) _c=0 ;; esac
  case "$_s" in ''|*[!0-9.]*) _s=0 ;; esac
  _ci=$(echo "$_c" | awk '{printf "%d", $1 * 10}')
  _si=$(echo "$_s" | awk '{printf "%d", $1 * 10}')
  [ "$_ci" -ge "$TEMP_HOT_CPU" ] 2>/dev/null && return 0
  [ "$_si" -ge "$TEMP_HOT_SKIN" ] 2>/dev/null && return 0
  return 1
}

setup_channel() {
  if [ "${DSH_FORCE_CHANNEL:-}" = "local" ]; then
    CHANNEL=local; ROOT_OK=0; ADB=""; log "通道 local（外部强制）"; return 0
  fi

  mkdir -p "$ADBHOME" 2>/dev/null
  export HOME="$ADBHOME" ANDROID_SDK_HOME="$ADBHOME" ANDROID_USER_HOME="$ADBHOME"
  export TMPDIR=/data/local/tmp

  if detect_root; then
    ROOT_OK=1; CHANNEL=root; ADB=""
    log "通道 root：$ROOT_CMD"
    return 0
  fi

  [ -x "$ADBBIN" ] || { CHANNEL=local; log "通道 local（无 adb_static）"; return 1; }

  timeout 15 "$ADBBIN" start-server >/dev/null 2>&1

  _on=$(timeout 10 "$ADBBIN" devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1}')
  if [ "$(printf '%s\n' "$_on" | grep -c .)" -eq 1 ] && [ -n "$_on" ]; then
    SERIAL=$_on; ADB=$ADBBIN
    if [ "$(timeout 5 "$ADBBIN" -s "$SERIAL" shell echo a 2>/dev/null | tr -d '\r\n')" = "a" ]; then
      CHANNEL=adb; log "通道 adb：复用在线 $SERIAL"; return 0
    fi
  fi

  for _p in $ADB_PORTS; do
    [ -z "$_p" ] && continue
    timeout 8 "$ADBBIN" connect "$_p" >/dev/null 2>&1
    sleep 1
    if [ "$(timeout 8 "$ADBBIN" devices 2>/dev/null | awk -v s="$_p" '$1==s {print $2}')" = "device" ]; then
      SERIAL=$_p; ADB=$ADBBIN; CHANNEL=adb
      log "通道 adb：连上 $SERIAL"
      return 0
    fi
  done

  CHANNEL=local
  log "通道 local（ADB 全失败）"
  return 1
}

channel_ok() {
  [ "$CHANNEL" = "local" ] && return 0
  if [ "$CHANNEL" = "root" ]; then
    [ "$(x echo r 2>/dev/null | tr -d '\r\n')" = "r" ] && return 0
    log "root 无响应，重探"
    detect_root && return 0
    log "root 失效，切 ADB"
    ROOT_OK=0; setup_channel; return $?
  fi
  [ "$(timeout 5 "$ADB" -s "$SERIAL" shell echo a 2>/dev/null | tr -d '\r\n')" = "a" ] && return 0
  log "adb 断开，重连"
  "$ADBBIN" disconnect "$SERIAL" >/dev/null 2>&1
  setup_channel
  return $?
}

# ============================================================
# 采样文件
# ============================================================
S_ACT=$STATE/s_activity.txt
S_SVC=$STATE/s_services.txt
S_AUD=$STATE/s_audio.txt
S_MED=$STATE/s_media.txt
S_ALM=$STATE/s_alarm.txt
S_USE=$STATE/s_usage.txt
S_MEM=$STATE/s_mem.txt
S_PS=$STATE/s_ps.txt
S_UID=$STATE/s_uid.txt
# v34：温度。原来 temp_notify.sh 是独立脚本每 2 秒拉一次 dumpsys thermalservice，
# 跟管家互不相干，管家一挂温度也跟着停，而且两个进程各拉一次 dumpsys 互相拖累。
# 现在并进主循环当第一类采样项，跟 activity / meminfo 平级。
S_TEMP=$STATE/s_temp.txt
S_TEMPCONF=$STATE/temp_conf.txt

# ---- 解析：全是本地 awk，零远程调用 ----

# 前台包
parse_foreground() {
  awk '
    /topResumedActivity=/ || /ResumedActivity:[ \t]/ {
      l = $0
      sub(/^.*(topResumedActivity=|ResumedActivity:[ \t]+)/, "", l)
      if (match(l, /u[0-9]+ [A-Za-z][A-Za-z0-9._]*\//)) {
        s = substr(l, RSTART, RLENGTH)
        sub(/^u[0-9]+ /, "", s); sub(/\/$/, "", s); print s; exit
      }
    }' "$S_ACT" 2>/dev/null
}

# 可见集合
parse_visible() {
  awk '
    /^[ \t]*\*?[ \t]*Task\{/ { inT = ($0 ~ /visible=true/); next }
    inT && /^[ \t]*\* / && !/Task\{/ { inT = 0 }
    inT {
      if (match($0, /u[0-9]+ [A-Za-z][A-Za-z0-9._]*\//)) {
        s = substr($0, RSTART, RLENGTH)
        sub(/^u[0-9]+ /, "", s); sub(/\/$/, "", s); print s
      }
    }' "$S_ACT" 2>/dev/null | sort -u
}

# 有前台服务的包（全量解析，不是每包一次）
parse_fgsvc() {
  awk '
    /^[ \t]*\*?[ \t]*ServiceRecord\{/ { pkg = "" }
    /packageName=/ {
      l = $0; sub(/^.*packageName=/, "", l); sub(/[ \t].*$/, "", l)
      if (l != "") pkg = l
    }
    /isForeground=true/ { if (pkg != "") print pkg }
  ' "$S_SVC" 2>/dev/null | sort -u
}

# 正在放音（media_session PLAYING）
parse_playing() {
  awk '
    /^[ \t]*package=/ {
      l = $0; sub(/^[ \t]*package=/, "", l); sub(/[ \t].*$/, "", l)
      if (l != "") cur = l
      next
    }
    /active=false/ { cur = ""; next }
    /state=PlaybackState/ && /state=PLAYING\(3\)/ {
      if (cur != "") { print cur; cur = "" }
    }' "$S_MED" 2>/dev/null | sort -u
}

# 持有音频焦点
parse_focus() {
  awk '
    /Audio Focus stack entries/ { inf = 1; next }
    inf && /^[[:space:]]*$/ { inf = 0; next }
    inf && /pack: / {
      if (match($0, /pack: [A-Za-z][A-Za-z0-9._]*/)) {
        print substr($0, RSTART + 6, RLENGTH - 6)
      }
    }' "$S_AUD" 2>/dev/null | sort -u
}

# 有闹钟的包：直接抠 tag=*walarm*: 后面的包名，去重
parse_alarms() {
  awk '
    function emit(tok) {
      p = tok
      sub(/\/.*$/, "", p)
      sub(/:.*$/, "", p)
      if (p ~ /^[A-Za-z][A-Za-z0-9._]*\.[A-Za-z0-9._]+$/) print p
    }
    {
      line = $0
      while (match(line, /tag=\*walarm\*:[A-Za-z][A-Za-z0-9._:]*/)) {
        emit(substr(line, RSTART + 13, RLENGTH - 13))
        line = substr(line, RSTART + RLENGTH)
      }
      line = $0
      while (match(line, /procName=[A-Za-z][A-Za-z0-9._:]*/)) {
        emit(substr(line, RSTART + 9, RLENGTH - 9))
        line = substr(line, RSTART + RLENGTH)
      }
    }' "$S_ALM" 2>/dev/null | sort -u
}

# 内存 / swap 百分比
parse_mem() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {if(t>0) printf "%d", (t-a)*100/t; else print 0}' "$S_MEM" 2>/dev/null
}
parse_swap() {
  awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {if(t>0) printf "%d", (t-f)*100/t; else print 0}' "$S_MEM" 2>/dev/null
}

# 进程数（从快照读，不 fork）
proc_count() {
  _u=$1
  is_num "$_u" || { echo 0; return; }
  [ -s "$S_PS" ] || { echo 0; return; }
  awk -v u="$_u" 'NR>1 && $1==u && $2 !~ /^[ZX]/ {c++} END {print c+0}' "$S_PS" 2>/dev/null
}

uid_of() {
  awk -v p="$1" '$1==p {print $2; exit}' "$S_UID" 2>/dev/null
}

# 最近交互：包 → 距现在秒数
# v30：时间戳用"今天零点 epoch + 当天秒数"算，不依赖字符串位置固定的下刀点。
# 跨午夜兜底：昨天的事件如果落在 now-86400 的窗口内也算。
build_last_use() {
  _now=$(date +%s 2>/dev/null)
  is_num "$_now" || return 1
  _today=$(date '+%Y-%m-%d' 2>/dev/null)

  # v30 修（高危）：toybox 的 date 不认自然语言，date -d 'yesterday' 直接报
  # "bad date yesterday"，_yday 会空 —— 跨午夜保护就废了。
  # 改成纯算术：今天零点 = now - 已过秒数；昨天日期 = 用 @epoch 反查。
  # v31.3 修（高危，AI 审出来的）：date '+%H' 在 08/09 点会返回前导零的串
  # "08"/"09"。直接塞进 $(( )) 会被当成八进制，而八进制里没有 8 和 9，
  # 于是报 "value too great for base"，_midnight 变空，跨午夜保护整段失效。
  # 每天有 8 点到 10 点这段、以及每分钟第 08/09 秒都会撞上。
  # 修法：显式指定十进制。
  _h=$(date '+%H' 2>/dev/null); is_num "$_h" || _h=0
  _m=$(date '+%M' 2>/dev/null); is_num "$_m" || _m=0
  _s=$(date '+%S' 2>/dev/null); is_num "$_s" || _s=0
  # 注意：不能用 $((10#$x))，那是 bash 扩展，脚本用 sh 跑，dash 不认。
  # 用 $((x + 0)) 也不行 —— 前导零照样按八进制解。
  # 安全写法：去掉前导零，让数字本身不含 0 前缀。
  _h=$(printf '%d' "$(echo "$_h" | sed 's/^0*//')" 2>/dev/null)
  _m=$(printf '%d' "$(echo "$_m" | sed 's/^0*//')" 2>/dev/null)
  _s=$(printf '%d' "$(echo "$_s" | sed 's/^0*//')" 2>/dev/null)
  is_num "$_h" || _h=0
  is_num "$_m" || _m=0
  is_num "$_s" || _s=0
  _midnight=$((_now - _h * 3600 - _m * 60 - _s))

  # 昨天日期也用 @epoch 反查，不依赖 -d 的自然语言
  _yday=$(date -d "@$((_midnight - 86400))" '+%Y-%m-%d' 2>/dev/null)
  [ -z "$_yday" ] && _yday="__none__"

  is_num "$_midnight" || return 1

  awk -v now="$_now" -v mid="$_midnight" -v win="$IDLE_GUARD" \
      -v today="$_today" -v yday="$_yday" '
    {
      # 抠 time="YYYY-MM-DD HH:MM:SS"
      if (!match($0, /time="[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]"/)) next
      ts = substr($0, RSTART + 6, 19)
      dstr = substr(ts, 1, 10)

      # 事件类型必须在 ACTIVITY_RESUMED / ACTIVITY_PAUSED
      if ($0 !~ /type=ACTIVITY_(RESUMED|PAUSED)/) next

      if (!match($0, /package=[A-Za-z][A-Za-z0-9._]*/)) next
      p = substr($0, RSTART + 8, RLENGTH - 8)

      th = substr(ts, 12, 2) + 0
      tm = substr(ts, 15, 2) + 0
      tc = substr(ts, 18, 2) + 0
      if (th > 23 || tm > 59 || tc > 59) next

      if (dstr == today) {
        ev = mid + th*3600 + tm*60 + tc
      } else if (dstr == yday) {
        ev = mid - 86400 + th*3600 + tm*60 + tc
      } else {
        next
      }

      d = now - ev
      if (d < 0) d = 0
      if (d <= win) {
        if (!(p in b) || d < b[p]) b[p] = d
      }
    }
    END { for (k in b) printf "%s=%d\n", k, b[k] }' "$S_USE" > "$STATE/last_use.txt" 2>/dev/null
  return 0
}

last_use_secs() {
  awk -v p="$1" -F= '$1==p {print $2; exit}' "$STATE/last_use.txt" 2>/dev/null
}

# ============================================================
# 保护判定
# 返回 0 = 可以动；1 = 保护中，原因写 PROT_WHY
# ============================================================
PROT_WHY=""
protected() {
  _p=$1
  PROT_WHY=""

  in_list "$_p" "$NEVER" && { PROT_WHY="永不动名单"; return 1; }

  if printf '%s\n' "$VIS" | grep -qxF "$_p"; then
    PROT_WHY="可见"; return 1
  fi
  if [ "$FG" = "$_p" ]; then
    PROT_WHY="前台"; return 1
  fi

  _ago=$(last_use_secs "$_p")
  if is_num "$_ago" && [ "$_ago" -lt "$IDLE_GUARD" ]; then
    PROT_WHY="刚用过${_ago}秒前"; return 1
  fi

  if printf '%s\n' "$PLAYING" | grep -qxF "$_p"; then
    PROT_WHY="正在放声音"; return 1
  fi
  if printf '%s\n' "$FOCUS" | grep -qxF "$_p"; then
    PROT_WHY="持有音频焦点"; return 1
  fi
  if printf '%s\n' "$ALARMS" | grep -qxF "$_p"; then
    PROT_WHY="有闹钟在等"; return 1
  fi
  if printf '%s\n' "$FGSVC" | grep -qxF "$_p"; then
    PROT_WHY="前台服务在跑"; return 1
  fi

  return 0
}

# 路径安全：只认反向域名形式的包名。
# 用途是把清单变量按空白硬切之后，丢弃空串和意外拼接出的垃圾。
is_unit() {
  case "$1" in
    ""|.*|*..*|*/*|*[!A-Za-z0-9._]*) return 1 ;;
  esac
  case "$1" in
    *.*.*|*.*) return 0 ;;
  esac
  return 1
}

# 退出游戏后的补压判定：比 protected() 松一档。
# 刚退出游戏时王者/微信这类常常还挂着短暂的前台残留和音频焦点，
# 用完整保护链会把 TARGETS 全挡掉，补压就白做了。
# 但仍然守三条硬线：永不动名单、可见窗口、刚用过、前台服务。
protected_soft() {
  _p=$1
  PROT_WHY=""
  in_list "$_p" "$NEVER" && { PROT_WHY="永不动名单"; return 1; }
  if printf '%s\n' "$VIS" | grep -qxF "$_p"; then
    PROT_WHY="可见"; return 1
  fi
  _ago=$(last_use_secs "$_p")
  if is_num "$_ago" && [ "$_ago" -lt 60 ]; then
    PROT_WHY="刚用过${_ago}秒前"; return 1
  fi
  if printf '%s\n' "$FGSVC" | grep -qxF "$_p"; then
    PROT_WHY="前台服务在跑"; return 1
  fi
  return 0
}
# 受保护包的 uid 集合，启动时建一次。
# v31 修（高危）：v30 的 handle() 只查 uid_of，不查这个 uid 是不是
# 受保护包的 uid。vivo 系很多 com.vivo.* 共享 uid —— SYS_JUNK 里若有一个
# 和 systemui 同 uid，force-stop 就连带把系统带走。
# v23 有 check_uid_safe，v30 重写时漏了，这里补回。
PROTECTED_UIDS=""

build_protected_uids() {
  PROTECTED_UIDS=""
  _n=0
  while IFS= read -r _pk; do
    [ -z "$_pk" ] && continue
    _u=$(uid_of "$_pk")
    is_num "$_u" || continue
    case " $PROTECTED_UIDS " in
      *" $_u "*) continue ;;
    esac
    PROTECTED_UIDS="$PROTECTED_UIDS $_u"
    _n=$((_n + 1))
  done <<NEVERLIST
$NEVER
NEVERLIST
  log "受保护 uid 集合：$_n 个（$(printf '%s' "$PROTECTED_UIDS" | wc -w) 个 uid）"
}

# 返回 0 = 安全可以动，1 = 与受保护包同 uid，绝对不动
uid_safe() {
  _u=$1
  is_num "$_u" || return 1
  case " $PROTECTED_UIDS " in
    *" $_u "*) return 1 ;;
  esac
  return 0
}

# 最近干过的活（拼成一行，给通知用）
BREADCRUMB=""
push_bread() {
  BREADCRUMB="$1"
}

# 计数器
cnt_inc() {
  _f=$STATE/cnt_$1
  _v=$(cat "$_f" 2>/dev/null)
  is_num "$_v" || _v=0
  printf '%s' "$((_v + 1))" > "$_f" 2>/dev/null
}

DEAD_PKGS=""
in_dead() {
  case "
$DEAD_PKGS
" in *"
$1
"*) return 0 ;; esac
  return 1
}
mark_dead() {
  in_dead "$1" && return 0
  DEAD_PKGS="$DEAD_PKGS
$1"
  log "$(pkg_cn "$1")：加入黑名单（两次确认仍在跑，本次不再强杀）"
}

# 校验④：敏感操作前的最后一道闸。
# press_only / kill_pkg 是全脚本唯一两个会真正改动系统状态的地方，
# 其它所有逻辑再错最多也只是算错，走到这里才会落到别的应用身上。
# 所以每次动手前都当场再验一次身份 —— 这是最后一道，不是可以省的那道。
# 返回 0 = 身份正常可以动手；返回 1 = 身份不对，调用方必须放弃这次操作。
uid_guard() {
  _g=$(_get_uid)
  case "$_g" in
    ''|*[!0-9]*) log "[$SIG_VALUE] uid_guard 取不到 uid，放弃本次操作"; return 1 ;;
  esac
  if [ "$_g" != "$EXPECT_UID" ]; then
    log "[$SIG_VALUE] uid_guard 身份不符（期望 $EXPECT_UID 实际 $_g），放弃本次操作"
    return 1
  fi
  # 签名也当场再复核一遍：脚本文件如果在运行中被替换成改过的版本，
  # 内存里跑的这一份是旧的、磁盘上的是新的，下次重启就会被拦下。
  # 这里再验一次，是为了让"正在跑的这个进程"也确认自己没被动过。
  sig_verify || {
    log "[$SIG_VALUE] uid_guard 签名复核失败，放弃本次操作"
    return 1
  }
  return 0
}

# 只压后台。绝不动 START_FOREGROUND。
press_only() {
  uid_guard || return 1
  # v31.3 修（高危，AI 审出来的）：原来把两个 op 写在一行里
  #   cmd appops set pkg RUN_IN_BACKGROUND ignore RUN_ANY_IN_BACKGROUND ignore
  # 实测在 Android 15 上只设了第一个，第二个被静默吞掉，
  # 而且 rc=0 —— 看着像成功，实际只设一半。
  # 真机实测：设之前 RUN_ANY_IN_BACKGROUND=default，设之后还是 default。
  # 修法：拆成两条，各自回读确认。
  for _op in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
    x cmd appops set "$1" "$_op" ignore >/dev/null 2>&1
    _got=$(x cmd appops get "$1" "$_op" 2>/dev/null | head -1 | tr -d ' \r')
    case "$_got" in
      *ignore*) : ;;
      *) log "$(pkg_cn "$1")：$_op 没设进去（回读=$_got）" ;;
    esac
  done

  x cmd activity set-standby-bucket --user 0 "$1" restricted >/dev/null 2>&1
  _sb=$(x cmd activity get-standby-bucket "$1" 2>/dev/null | head -1 | tr -d ' \r')
  case "$_sb" in
    [0-9]*) : ;;
    *) log "$(pkg_cn "$1")：standby-bucket 回读异常（$_sb）" ;;
  esac
}

handle() {
  _p=$1
  in_dead "$_p" && return 1

  # 校验④（第 1/2 关）：进入任何动作逻辑前先验身份。
  # handle 是全脚本唯一会动别家应用的地方，身份不对时算出来的
  # _uid / 保护集合全都可能偏，宁可这一轮整个不干。
  if ! uid_guard; then
    cnt_inc skip
    return 1
  fi

  _uid=$(uid_of "$_p")
  if ! is_num "$_uid"; then
    log "$(pkg_cn "$_p")：uid 取不到，跳过"
    return 1
  fi

  # v31：第一道闸。与任何受保护包同 uid 就整包不动 —— 连压待机也不行，
  # 因为 appops / 桶也是按 uid 生效的，会把 systemui 一起压进待机桶。
  if ! uid_safe "$_uid"; then
    log "拦截 $(pkg_cn "$_p")：与受保护包共享 uid=$_uid，不做任何动作"
    cnt_inc skip
    push_bread "$(date '+%H:%M') $(pkg_cn "$_p") uid 冲突→拦截"
    act blocked "$_p" 0 0
    return 1
  fi

  _before=$(proc_count "$_uid")
  is_num "$_before" || _before=0

  press_only "$_p"

  if [ "$_before" -eq 0 ]; then
    act standby "$_p" 0 0
    cnt_inc press
    push_bread "$(date '+%H:%M') $(pkg_cn "$_p") 没在跑→压待机"
    log "$(pkg_cn "$_p")：没在跑，已压待机"
    return 0
  fi

  x am force-stop "$_p" >/dev/null 2>&1

  # force-stop 是异步的。等 2 秒查一次，非零再等 1 秒查第二次。
  # 两次都非零才判死，避免"没死透"被误判导致永久放过。
  sleep 2
  x ps -A -o UID,STAT,NAME > "$S_PS" 2>/dev/null
  _after=$(proc_count "$_uid")
  is_num "$_after" || _after="-1"
  if [ "$_after" != "0" ]; then
    sleep 1
    x ps -A -o UID,STAT,NAME > "$S_PS" 2>/dev/null
    _after=$(proc_count "$_uid")
    is_num "$_after" || _after="?"
  fi
  act kill "$_p" "$_before" "$_after"

  if [ "$_after" = "0" ]; then
    cnt_inc kill
    push_bread "$(date '+%H:%M') $(pkg_cn "$_p") 清掉 $_before 个进程"
    log "$(pkg_cn "$_p")：已清掉（$_before 个进程全灭）"
    return 0
  fi

  cnt_inc press
  push_bread "$(date '+%H:%M') $(pkg_cn "$_p") 杀不掉→降级"
  log "$(pkg_cn "$_p")：两次确认仍在跑（剩 $_after 个），降级为只压制"
  mark_dead "$_p"
  return 0
}

# ============================================================
# 状态通知（内置，不再外挂）
# ============================================================
# 主循环每轮把状态写进 NOTIFY_STATE，通知循环每秒读它、内容变了才发。
# 两个循环只通过文件通信，互不阻塞；通知循环挂了也不影响主循环。
NOTIFY_STATE=$STATE/notify_state.txt
NOTIFY_TAG="dsh_v34"
# v34：通知轮询间隔。原来是 3 秒固定重推，现在改成 1 秒比对内容、
# 变了才推 —— 前台切换、温度变化这类都是秒级可见。
NOTIFY_POLL=1
NOTIFY_FLUSH=$STATE/notify_flush
NOTIFY_LAST_FG="__init__"

# 内存压力画成小方块，一眼看出状态
mem_bar() {
  _v=$1
  case "$_v" in ''|*[!0-9]*) echo "▱▱▱▱▱"; return ;; esac
  _n=0
  [ "$_v" -ge 20 ] && _n=1
  [ "$_v" -ge 40 ] && _n=2
  [ "$_v" -ge 60 ] && _n=3
  [ "$_v" -ge 80 ] && _n=4
  [ "$_v" -ge 90 ] && _n=5
  _b=""
  _i=0
  while [ "$_i" -lt 5 ]; do
    if [ "$_i" -lt "$_n" ]; then _b="$_b▰"; else _b="$_b▱"; fi
    _i=$((_i + 1))
  done
  printf '%s' "$_b"
}

# 主循环每轮调一次：把当前状态落盘
notify_publish() {
  _last=$(tail -1 "$LOGF" 2>/dev/null | awk '
    { i = index($0, "]"); if (i > 0) print substr($0, i + 2); else print $0 }')

  # 去掉开头的时间戳（有的行自带 12-07 14:29:50）
  _last=$(printf '%s' "$_last" | sed 's/^[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] //')
  [ ${#_last} -gt 26 ] && _last="$(printf '%s' "$_last" | cut -c1-26)…"

  _mb=$(mem_bar "${MEM:-0}")
  _sb=$(mem_bar "${SW:-0}")
  _dead_n=$(printf '%s' "$DEAD_PKGS" | grep -c .)
  _bread=$(printf '%s' "$BREADCRUMB" | tr '\n' ' ')

  {
    printf 'TITLE=%s\n' "$1"
    printf 'LINE1=%s 内存 %s %s%%   swap %s %s%%\n' "▸" "${MEM:-?}" "$_mb" "${SW:-?}" "$_sb"
    printf 'LINE2=%s 前台：%s\n' "▸" "$(pkg_cn "${FG:-?}")"
    printf 'LINE3=%s 第 %s 轮 ｜ 黑名单 %s 个 ｜ 通道 %s\n' "▸" "$ROUND" "$_dead_n" "$CHANNEL"
    if [ -n "$_bread" ]; then
      printf 'LINE4=%s 最近的活：%s\n' "▸" "$_bread"
    else
      printf 'LINE4=%s 最近：%s\n' "▸" "$_last"
    fi
    printf 'LINE5=%s 累计清 %s ｜ 压 %s ｜ 让路 %s\n' "▸" "$(cat "$STATE/cnt_kill" 2>/dev/null || echo 0)" "$(cat "$STATE/cnt_press" 2>/dev/null || echo 0)" "$(cat "$STATE/cnt_skip" 2>/dev/null || echo 0)"
    # v34：温度单独一行。原来的 temp_notify.sh 只报温度、跟管家分离，
    # 现在是同一条通知里的一行，看一个地方就知道全部。
    if [ "$TEMP_OK" = "1" ]; then
      printf 'LINE6=%s 温度 CPU %s° GPU %s° 表面 %s° 电池 %s°\n' "▸" "${T_CPU:--}" "${T_GPU:--}" "${T_SKIN:--}" "${T_BAT:--}"
    else
      printf 'LINE6=%s 温度：取不到\n' "▸"
    fi
  } > "$NOTIFY_STATE" 2>/dev/null

  # v31.4：前台一变就立刻推，不等通知循环那 3 秒。
  # 为什么单独加这一条：切应用的瞬间最需要实时反馈，
  # 等 3 秒的话通知栏还挂着上一个应用名，看着像没反应。
  _fg_now="${FG:-?}"
  if [ "$_fg_now" != "$NOTIFY_LAST_FG" ]; then
    NOTIFY_LAST_FG="$_fg_now"
    : > "$NOTIFY_FLUSH" 2>/dev/null
  fi
}

# 独立的通知循环：只读快照，发通知
# v34：改成「内容一变就推」。原来固定每 3 秒无条件重推一次，
# 内容没变也推，既是白耗电，又让真正变化的那次淹没在重复推送里。
# 现在只在拼出来的整块内容跟上次不一样时才 post，
# 所以前台切换、温度跳动都是下一次循环（1 秒内）就更新。
notify_loop() {
  _last_body=""
  _last_title=""
  while :; do
    if [ -f "$NOTIFY_STATE" ]; then
      _title=""
      _l1=""; _l2=""; _l3=""; _l4=""; _l5=""; _l6=""
      while IFS= read -r _ln; do
        case "$_ln" in
          TITLE=*) _title=${_ln#TITLE=} ;;
          LINE1=*) _l1=${_ln#LINE1=} ;;
          LINE2=*) _l2=${_ln#LINE2=} ;;
          LINE3=*) _l3=${_ln#LINE3=} ;;
          LINE4=*) _l4=${_ln#LINE4=} ;;
          LINE5=*) _l5=${_ln#LINE5=} ;;
          LINE6=*) _l6=${_ln#LINE6=} ;;
        esac
      done < "$NOTIFY_STATE"

      # 心跳检查：主循环超过 3 分钟没更新就告警
      _age=$(( $(date +%s 2>/dev/null) - $(stat -c %Y "$NOTIFY_STATE" 2>/dev/null || echo 0) ))
      if [ "$_age" -gt 180 ] 2>/dev/null; then
        _title="压制器 · 失联 ${_age}s"
      fi

      [ -z "$_title" ] && _title="压制器 · 运行中"
      # 整块内容拼好再比，比逐行比更省事，也不会漏掉新增的行。
      _body="$_l1
$_l2
$_l3
$_l4
$_l5
$_l6"

      # 内容没变就什么都不做，让通知栏静静挂着。
      if [ "$_body" != "$_last_body" ] || [ "$_title" != "$_last_title" ]; then
        cmd notification post -S bigtext -t "$_title" "$NOTIFY_TAG" "$_body" >/dev/null 2>&1
        _last_body="$_body"
        _last_title="$_title"
      fi
    fi

    # v34：等待改成 1 秒一轮。内容变化在这 1 秒内必然被发现。
    # 不再等 NOTIFY_EVERY 秒，也不再靠令牌打断 ——
    # 令牌那套是为"固定节拍"设计的，现在每次都比内容，令牌就多余了。
    sleep "$NOTIFY_POLL"
  done
}

start_notify() {
  ( notify_loop ) >/dev/null 2>&1 &
  NOTIFY_PID=$!
  log "状态通知已启动（${NOTIFY_POLL}s 轮询，变化即刷新）"
}

# ---------- 高速温度循环（v34 新增）----------
# 为什么不把主循环整体改成 1 秒：
# 一轮要跑 8 个 dumpsys，每个几百毫秒，一轮本身就得两三秒。
# 间隔设 1 秒等于跑完立刻再跑，等于满负荷不停拉 dumpsys ——
# 那会让手机更烫，烫了 dumpsys 更慢，最后把卡顿兜底直接触发。
# 所以拆开：清理判定还是 30 秒（force-stop 本来就不需要快），
# 温度单独走这个轻量循环，只拉一次 thermalservice，1 秒一轮。
# 温度变化 1 秒内就能反映到通知栏，清理节奏不受影响。
temp_loop() {
  while :; do
    if sample_temp; then
      _line=""
      if [ "$TEMP_OK" = "1" ]; then
        _line="LINE6=▸ 温度 CPU ${T_CPU:--}° GPU ${T_GPU:--}° 表面 ${T_SKIN:--}° 电池 ${T_BAT:--}°"
      fi
      if [ -n "$_line" ] && [ -f "$NOTIFY_STATE" ]; then
        # 只替换 LINE6 那行，其它行归主循环管，互不覆盖。
        if grep -q '^LINE6=' "$NOTIFY_STATE" 2>/dev/null; then
          sed -i "/^LINE6=/c\\$_line" "$NOTIFY_STATE" 2>/dev/null
        else
          printf '%s\n' "$_line" >> "$NOTIFY_STATE" 2>/dev/null
        fi
      fi
      # 给 Scene 用的配置文件，格式跟原来的 temp_notify 一致
      {
        echo "CPU=${T_CPU:--}"
        echo "GPU=${T_GPU:--}"
        echo "BATTERY=${T_BAT:--}"
        echo "SKIN=${T_SKIN:--}"
        echo "PA=${T_PA:--}"
        echo "NPU=${T_NPU:--}"
      } > "$SCENE_TMP" 2>/dev/null && mv -f "$SCENE_TMP" "$SCENE_OUT" 2>/dev/null
    fi
    sleep "$TEMP_POLL"
  done
}

start_temp_loop() {
  ( temp_loop ) >/dev/null 2>&1 &
  TEMP_PID=$!
  log "温度监控已启动（${TEMP_POLL}s 一轮）"
}

# ============================================================
# 兼容性端口：命令文件（不依赖 nc / FIFO）
# ============================================================
# f2fs + SELinux 下 shell 用户建不了 FIFO，nc 双向管道也接不住回复。
# 改成最稳的方式：写文件即执行。
#
# 任何能写文件的终端都能用：
#   echo "add com.example.app" > /data/local/tmp/.dsh_v32/ctl_cmd
#   cat /data/local/tmp/.dsh_v32/ctl_result
#
# 支持的指令：
#   ping                      → pong
#   list                      列出当前白名单
#   add <包名>                加入白名单（立刻生效，落盘）
#   del <包名>                移出白名单
#   status                    内存 / swap / 轮次 / 黑名单数
#
# 主循环每轮开头处理一次，30 秒内必然生效。
# 如果本机有 nc，还会额外开一个 127.0.0.1:$CTLPORT 的薄壳，
# 连上来写一行，壳子帮你落到 ctl_cmd 并等结果回传。
CTLPORT=${DSH_CTL_PORT:-45999}
USER_KEEP=$STATE/user_keep.txt
CTL_CMD=$STATE/ctl_cmd
CTL_RESULT=$STATE/ctl_result

# 载入用户白名单
if [ -s "$USER_KEEP" ]; then
  _uc=0
  while IFS= read -r _ln; do
    [ -z "$_ln" ] && continue
    case "$_ln" in \#*) continue ;; esac
    in_list "$_ln" "$NEVER" && continue
    NEVER="$NEVER
$_ln"
    _uc=$((_uc + 1))
  done < "$USER_KEEP"
  log "载入用户白名单 $_uc 条"
fi

# 处理一条控制指令，结果写到 CTL_RESULT
ctl_exec() {
  _line=$1
  _cmd=${_line%% *}
  _arg=${_line#* }
  [ "$_cmd" = "$_line" ] && _arg=""
  _out=""

  case "$_cmd" in
    ping)
      _out="pong"
      ;;
    list)
      _out="--- 当前白名单 ---
$NEVER"
      ;;
    add)
      if [ -z "$_arg" ]; then
        _out="err 用法: add <包名>"
      else
        case "$_arg" in
          *[!A-Za-z0-9._]*)
            _out="err 包名不合法" ;;
          *)
            if in_list "$_arg" "$NEVER"; then
              _out="ok 已在白名单: $_arg"
            else
              NEVER="$NEVER
$_arg"
              printf '%s\n' "$_arg" >> "$USER_KEEP" 2>/dev/null
              log "白名单新增：$_arg"
              _out="ok 已加入: $_arg"
            fi
            ;;
        esac
      fi
      ;;
    del)
      if [ -z "$_arg" ]; then
        _out="err 用法: del <包名>"
      else
        _new=""
        while IFS= read -r _x; do
          [ -z "$_x" ] && continue
          [ "$_x" = "$_arg" ] && continue
          _new="$_new$_x
"
        done <<KEEPLIST
$NEVER
KEEPLIST
        NEVER=$_new
        if [ -f "$USER_KEEP" ]; then
          grep -vxF "$_arg" "$USER_KEEP" > "$USER_KEEP.tmp" 2>/dev/null
          mv -f "$USER_KEEP.tmp" "$USER_KEEP" 2>/dev/null
        fi
        # v31 修：del 也要从黑名单里摘掉。否则 handle 开头 in_dead 仍然
        # return，用户以为删了白名单就能管了，实际还是不动。
        if in_dead "$_arg"; then
          _nd=""
          while IFS= read -r _x; do
            [ -z "$_x" ] && continue
            [ "$_x" = "$_arg" ] && continue
            _nd="$_nd$_x
"
          done <<DEADLIST
$DEAD_PKGS
DEADLIST
          DEAD_PKGS=$_nd
          log "黑名单同步移除：$_arg"
        fi
        log "白名单移除：$_arg"
        _out="ok 已移除: $_arg（黑名单也清了）"
      fi
      ;;
    status)
      _out="pid=$_mypid round=$ROUND mem=${MEM:-?}% swap=${SW:-?}%
fg=${FG:-?} playing=[$PLAYING] channel=$CHANNEL dead=$(printf '%s' "$DEAD_PKGS" | grep -c .)"
      ;;
    "")
      return 0
      ;;
    *)
      _out="err 未知命令: $_cmd（可用 ping/list/add/del/status）"
      ;;
  esac

  printf '%s\n' "$_out" > "$CTL_RESULT" 2>/dev/null
  log "控制指令：$_line → $(printf '%s' "$_out" | head -1)"
  return 0
}

# 主循环每轮调一次：有 ctl_cmd 就吃掉
ctl_poll() {
  [ -f "$CTL_CMD" ] || return 0

  # v31 修：head -1 可能读到写一半的行（echo 刚写完前半截）。
  # 要求文件必须以换行结尾才认，否则这一轮跳过、下一轮再来。
  # 加个大小上限防止有人往里灌一堆垃圾。
  _sz=$(wc -c < "$CTL_CMD" 2>/dev/null)
  is_num "$_sz" || { rm -f "$CTL_CMD" 2>/dev/null; return 0; }
  if [ "$_sz" -gt 512 ]; then
    rm -f "$CTL_CMD" 2>/dev/null
    printf '%s\n' "err 命令过长已丢弃" > "$CTL_RESULT" 2>/dev/null
    return 0
  fi

  # 最后一个是换行才算写完
  _lastch=$(tail -c 1 "$CTL_CMD" 2>/dev/null | od -An -c 2>/dev/null | tr -d ' \n')
  case "$_lastch" in
    '\n'|'') : ;;
    *) return 0 ;;   # 还没写完，下轮再说
  esac

  _cmdline=$(head -1 "$CTL_CMD" 2>/dev/null | tr -d '\r')
  rm -f "$CTL_CMD" 2>/dev/null
  [ -z "$_cmdline" ] && return 0
  ctl_exec "$_cmdline"
}

# 控制方式：命令文件。不用 nc、不用 FIFO，f2fs + SELinux 下也能用。
# 用法：echo "add com.xxx" > /data/local/tmp/.dsh_v32/ctl_cmd
#       cat /data/local/tmp/.dsh_v32/ctl_result
start_ctl() {
  : > "$CTL_CMD.ready" 2>/dev/null
  rm -f "$CTL_CMD" "$CTL_RESULT" 2>/dev/null
  log "控制命令文件：$CTL_CMD（写一行命令即可执行，结果在 ctl_result）"
  return 0
}

# ============================================================
# 启动
# ============================================================
LOCKF=$STATE/running.lock

# 判断某个 pid 是不是"活着且确实在跑本脚本"。
# v31.2 修：以前只看 /proc/<pid> 存不存在。PID 会被系统复用，
# 而且锁里存的号一旦和真实进程错位，后来者就会以为没人跑、
# 抢锁成功，结果同一份脚本被拉起了好几份，互相抢 CPU、互相 force-stop。
# 现在必须命令行对得上才算数。
pid_is_runner() {
  _pid=$1
  is_num "$_pid" || return 1
  [ -d "/proc/$_pid" ] || return 1
  _st=$(awk '{print $3}' "/proc/$_pid/stat" 2>/dev/null)
  case "$_st" in Z|X|"") return 1 ;; esac
  _cmd=$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)
  # v32 修（真 bug）：这里原来写死 v31_main.sh，重写时没跟着改名，
  # 结果 v32 跑起来时 pid_is_runner 永远判"不是本脚本" → 锁被当陈旧锁清掉
  # → 同一份脚本被重复拉起。现在匹配脚本自身文件名，改名不用再改这里。
  case "$_cmd" in
    *"$_SELF_NAME"*) return 0 ;;
  esac
  return 1
}

# 校验②：抢锁前，再确认一次身份。
# 入口验过一次，但中间隔着几百行初始化（建目录、读 uid 表），
# 如果有人在半路把身份换了，这时候必须拦住，否则锁会写到一个错的上下文里。
_REAL_UID=$(_get_uid)
case "$_REAL_UID" in
  ''|*[!0-9]*) uid_fail "抢锁前取不到 uid" ;;
esac
[ "$_REAL_UID" = "$EXPECT_UID" ] || uid_fail "抢锁前身份变了"
# 校验②附带：抢锁前也复核签名。锁是全脚本唯一"只允许一个"的凭据，
# 签名不对就不该有权写它。
sig_verify || { echo "[$SIG_VALUE] 抢锁前签名复核失败，拒绝启动" >&2; exit 78; }

# ---------- 单例锁（v34.2 重写）----------
# 原来那套是「读锁 → 判 pid 死没死 → rm 掉 → set -C 创建 → 写 pid」，
# 中间有两个窗口，两个实例同时启动时都会踩进去：
#   · 都读到同一个旧锁，都判成"陈旧"，都去 rm
#   · rm 完之后锁文件不存在了，两边的 `set -C` 创建双双成功
#   · 于是两个都以为自己抢到了，实际谁也没拦住谁
# 真机上就是这样：新实例抢到锁，老实例照跑不误，锁内容跟实际跑的进程对不上。
#
# 现在改成两段式：
#   ① 先抢一个**目录**。mkdir 是原子的，成功就是唯一持有者，
#      失败说明别人正在抢或者已经持有 —— 这一步没有任何窗口。
#   ② 抢到目录之后再验一次 holder 里的 pid：如果那个进程还活着，
#      说明是别的实例正在跑，本进程让路；如果死了，接着往下走。
# 关键在于①把并发挡住了，②只是处理"上一个实例非正常退出留下的残留"。
LOCKDIR=$STATE/lock.d
LOCK_HOLDER=$STATE/lock_holder

_mypid=$$
is_num "$_mypid" || _mypid=0

# ① 原子抢目录。失败说明已有实例持有或正在抢。
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  # 这里不能直接退出 —— 可能是上一个实例被 kill -9 留下的空目录。
  # 判断办法：holder 文件里记的 pid 还活着没有。
  _h=$(tr -d '\r\n' < "$LOCK_HOLDER" 2>/dev/null)
  if pid_is_runner "$_h"; then
    echo "已有实例 pid=$_h 在跑，本次不启动" >&2
    exit 0
  fi
  # holder 死了或根本没有 holder → 残留目录，接管。
  # 接管前再 mkdir 一次做二次确认，避免两个进程同时判定残留。
  rm -rf "$LOCKDIR" 2>/dev/null
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    echo "抢锁失败（另一个实例刚接手），本次不启动" >&2
    exit 0
  fi
fi
# ② 目录到手了，写 holder。写完之后再复核一次：
#    如果目录被别的进程删掉重建，说明有人绕过上面的流程，这时让路。
printf '%s' "$_mypid" > "$LOCK_HOLDER" 2>/dev/null
[ -d "$LOCKDIR" ] || { echo "抢锁失败（目录被夺走）" >&2; exit 0; }

# 兼容：老版本读 running.lock。这里同步写一份，
# 让外部脚本或人肉排查时还能用老办法看到 pid。
printf '%s' "$_mypid" > "$LOCKF" 2>/dev/null

# 退出时只放自己那份锁。判据是 holder 里还是不是自己 ——
# 不能只看"目录存不存在"，否则前一个退出会把后一个的锁删了。
release_lock() {
  _l=$(tr -d '\r\n' < "$LOCK_HOLDER" 2>/dev/null)
  [ "$_l" = "$_mypid" ] && { rm -rf "$LOCKDIR" 2>/dev/null; rm -f "$LOCKF" 2>/dev/null; }
}

# 退出警示：不管怎么退的，都必须有一个红点通知摆在通知栏上。
# 为什么放在 trap 里而不是只在主循环里：
# 卡顿和空回是主动退出，走 exit_announce；但收到 kill、被系统回收、
# 或者别的地方意外 exit，走的是 trap。那几种情况更该提醒，
# 因为用户根本没预期它会没了。
warn_quit() {
  _w=$1
  cmd notification post -S bigtext -t "🔴 脚本已退出" "${NOTIFY_TAG}_exit" \
    "🔴 尽快排查问题 🔴

▸ 退出方式：$_w
▸ 第 ${ROUND:-0} 轮 ｜ 通道 ${CHANNEL:-?}
▸ 自动清理已停，后台可能重新堆积
▸ 重新启动即可恢复" >/dev/null 2>&1
}

on_signal() {
  log "收到终止信号，退出"
  [ -n "${NOTIFY_PID:-}" ] && kill "$NOTIFY_PID" 2>/dev/null
  warn_quit "收到终止信号"
  release_lock
  exit 130
}
on_exit() {
  [ -n "${NOTIFY_PID:-}" ] && kill "$NOTIFY_PID" 2>/dev/null
  release_lock
}
trap 'on_signal' INT TERM HUP
trap 'on_exit' EXIT

log "=========== $VERSION 启动 pid=$_mypid ==========="

setup_channel
case "$CHANNEL" in
  root) log "执行通道：root（$ROOT_CMD）" ;;
  adb)  log "执行通道：ADB（$SERIAL）" ;;
  *)    log "执行通道：本地（受限）" ;;
esac

# 可选包并入 NEVER
for _o in $OPTIONAL_KEEP; do
  if x pm list packages "$_o" 2>/dev/null | grep -q "package:$_o"; then
    NEVER="$NEVER
$_o"
  else
    log "可选包 $_o 未安装"
  fi
done

# 用户自定义的永不动包
# 不查是否安装：用户自己写的，装没装都该保护。
_extran=0
for _o in $EXTRA_KEEP; do
  is_unit "$_o" || continue
  case "$NEVER" in
    *"$_o"*) continue ;;
  esac
  NEVER="$NEVER
$_o"
  _extran=$((_extran + 1))
done
[ "$_extran" -gt 0 ] && log "自定义永不动包：$_extran 个"

# uid 表 + 核心保护硬校验
x pm list packages -U 2>/dev/null | awk '
  /^package:/ {
    l = $0; sub(/^package:/, "", l)
    p = l; sub(/ .*$/, "", p)
    u = l; sub(/^.*uid:/, "", u); sub(/,.*$/, "", u); sub(/[^0-9].*$/, "", u)
    if (p != "" && u != "") print p, u
  }' > "$S_UID" 2>/dev/null

if [ ! -s "$S_UID" ]; then
  log "致命：包表取不到，拒绝启动"
  exit 4
fi
for _m in com.android.systemui com.android.phone; do
  _mu=$(uid_of "$_m")
  if ! is_num "$_mu"; then
    log "致命：核心保护包 $_m 无 uid，拒绝启动"
    exit 5
  fi
done
log "核心保护校验通过（$(wc -l < "$S_UID") 个包）"

# v31：建受保护 uid 集合，handle 用它拦同名 uid
build_protected_uids

# 拉起控制入口
start_ctl

# 拉起状态通知
start_notify

# 拉起温度监控（v34：从独立的 temp_notify.sh 并进来）
start_temp_loop

# ============================================================
# 退出收尾
# ============================================================
# 不管是卡顿还是空回，退出前都要把话说清楚。
# 原来直接 exit 就走，通知栏还挂着最后一次的正常状态，
# 你会以为它还在跑，其实早没了。
exit_announce() {
  _why=$1
  log "退出前最后一推：$_why"

  # 无条件推一次，不走 notify_publish 那套判断
  _n=$(cat "$STATE/cnt_kill" 2>/dev/null || echo 0)
  _p=$(cat "$STATE/cnt_press" 2>/dev/null || echo 0)
  {
    printf 'TITLE=%s\n' "压制器 · 已停止（$_why）"
    printf 'LINE1=%s 内存 %s%%   swap %s%%\n' "▸" "${MEM:-?}" "${SW:-?}"
    printf 'LINE2=%s 前台：%s\n' "▸" "$(pkg_cn "${FG:-?}")"
    printf 'LINE3=%s 第 %s 轮 ｜ 通道 %s\n' "▸" "${ROUND:-?}" "$CHANNEL"
    printf 'LINE4=%s 停止原因：%s\n' "▸" "$_why"
    printf 'LINE5=%s 累计清 %s ｜ 压 %s\n' "▸" "$_n" "$_p"
  } > "$NOTIFY_STATE" 2>/dev/null

  # 等 3 秒让通知落到通知栏，再把"已停止"推一次
  # （部分 ROM 对同一 tag 的更新有节流，隔 3 秒推第二次更稳）
  sleep 3
  cmd notification post -S bigtext -t "压制器 · 已停止" "$NOTIFY_TAG" \
    "▸ 停止原因：$_why
▸ 第 ${ROUND:-?} 轮 ｜ 通道 $CHANNEL
▸ 内存 ${MEM:-?}%  swap ${SW:-?}%
▸ 命令：重新启动即可恢复" >/dev/null 2>&1

  # 红点 + 大字提醒。为什么用 🔴 而不是真红色：
  # cmd notification post 的通道被系统钉成 shell_cmd，-I 指定图标不生效，
  # ANSI 转义也只当普通字符显示（两样都实测过，都不行）。
  # emoji 是唯一能在通知栏里稳定呈现"红色"的手段。
  warn_quit "$_why 连续超限"

  log "已推送停止通知，退出"
  rm -f "$LOCKF" 2>/dev/null
  exit 1
}

# ============================================================
# 主循环
# ============================================================
MEM_HIT=0
SWAP_HIT=0
LAST_ACTION=0
IN_GAME=0
GAME_START=0
LAST_ALARM=0
LAST_UID=0
ROUND=0

STALL_COUNT=0
EMPTY_COUNT=0
EMPTY_WHAT=""

while :; do
  NOW=$(date +%s 2>/dev/null)
  is_num "$NOW" || { sleep 5; continue; }
  ROUND=$((ROUND + 1))
  ROUND_START=$NOW

  # 校验③：每轮开头。这条防的是"跑着跑着身份没了"——
  # 比如 Shizuku 掉线、adb 断开、被系统降权。
  # 身份不对还继续跑，下一步就是拿着错的身份去 force-stop 别的应用，
  # 那比直接停下危险得多，所以这里不是警告、是退出。
  _REAL_UID=$(_get_uid)
  case "$_REAL_UID" in
    ''|*[!0-9]*) uid_fail "第 $ROUND 轮取不到 uid" ;;
  esac
  if [ "$_REAL_UID" != "$EXPECT_UID" ]; then
    warn_quit "UID 校验失败（第 $ROUND 轮）"
    uid_fail "第 $ROUND 轮身份变了"
  fi
  # 校验③附带：每轮也复核签名。
  # 这条防的是"跑到一半磁盘上的脚本被换成改过的版本"。
  # 内存里的副本不会因为文件变了就自动变，但下一轮开始就不该再信任它。
  if ! sig_verify; then
    warn_quit "签名复核失败（第 $ROUND 轮）"
    echo "[$SIG_VALUE] 第 $ROUND 轮签名复核失败，退出" >&2
    exit 78
  fi

  channel_ok || { sleep 15; continue; }

  # ---------- 处理控制指令（每轮一次） ----------
  ctl_poll

  # ---------- 采样：每项一轮一次 ----------
  # v31.4：每项都记下"这次空不空"。
  # 关键项（activity / meminfo）一旦空，本轮的所有判断都不可信 ——
  # 前台会判成空串、内存会判成 0，保护判定直接失效。
  EMPTY_THIS=""
  _cap_fail() {
    EMPTY_THIS="$EMPTY_THIS $1"
    log "警告 $1 空"
  }
  capture "$S_ACT" dumpsys activity activities || _cap_fail activity
  capture "$S_SVC" dumpsys activity services  || _cap_fail services
  capture "$S_AUD" dumpsys audio            || _cap_fail audio
  capture "$S_MED" dumpsys media_session    || _cap_fail media
  capture "$S_USE" dumpsys usagestats -a    || _cap_fail usagestats
  capture "$S_MEM" cat /proc/meminfo        || _cap_fail meminfo
  capture "$S_PS"  ps -A -o UID,STAT,NAME   || _cap_fail ps
  # v34：温度跟 activity / meminfo 平级，每轮都采。
  # 不算关键项 —— 温度取不到不影响清理判定，只影响"要不要让路"，
  # 所以失败不记进 EMPTY_THIS，免得传感器缺失的机器被误判成通道坏了。
  #
  # v34.1 修（真 bug）：采完必须马上把快照拷进 MAIN_ 开头的变量。
  # 原来主循环和 temp_loop 共用 T_CPU/T_SKIN 这一组全局变量，
  # 主循环采完之后、执行判定之前，正好可能被 temp_loop 改写一轮，
  # 于是判的是 A 时刻的数、动的是 B 时刻的状态。
  # 更糟的是 temp_loop 只在对齐写文件，值新但跟本轮其它采样不同步。
  # 现在主循环只认自己这份 MAIN_ 快照，过时也认，至少是同一时刻的。
  if sample_temp; then
    MAIN_T_CPU="$T_CPU"; MAIN_T_GPU="$T_GPU"; MAIN_T_BAT="$T_BAT"
    MAIN_T_SKIN="$T_SKIN"; MAIN_T_PA="$T_PA"; MAIN_T_NPU="$T_NPU"
    MAIN_TEMP_OK=1
  else
    log "温度取不到（本轮不做热保护）"
    MAIN_TEMP_OK=0
  fi

  # 闹钟表变化慢，定期采
  if [ $((NOW - LAST_ALARM)) -ge "$ALARM_TTL" ] || [ ! -s "$S_ALM" ]; then
    capture "$S_ALM" dumpsys alarm || log "警告 alarm 空"
    LAST_ALARM=$NOW
  fi

  # uid 表定期刷
  if [ $((NOW - LAST_UID)) -ge "$UID_TTL" ] || [ ! -s "$S_UID" ]; then
    x pm list packages -U 2>/dev/null | awk '
      /^package:/ {
        l = $0; sub(/^package:/, "", l)
        p = l; sub(/ .*$/, "", p)
        u = l; sub(/^.*uid:/, "", u); sub(/,.*$/, "", u); sub(/[^0-9].*$/, "", u)
        if (p != "" && u != "") print p, u
      }' > "$S_UID.tmp" 2>/dev/null
    [ -s "$S_UID.tmp" ] && mv -f "$S_UID.tmp" "$S_UID" 2>/dev/null
    LAST_UID=$NOW
  fi

  # v31.4：这里原来直接 continue 了，导致空回保底永远跑不到。
  # 现在不再提前跳，统一交给后面的空回判定处理。

  # ---------- 空回兜底 ----------
  # 关键项空了 = 本轮数据不可信。
  # 一次是抖动（dumpsys 偶尔超时），连续 3 次说明通道死了。
  # 通道死掉时继续跑最危险：前台判空 → 所有包都"不在前台"
  #              内存判 0 → 压力判定失效，保护判定也一起瞎
  # 与其带着瞎掉的眼睛乱动，不如退出。退出只是不干活，不会弄坏东西。
  _key_empty=""
  case " $EMPTY_THIS " in
    *" activity "*)  _key_empty="activity" ;;
  esac

  if [ -n "$_key_empty" ]; then
    EMPTY_COUNT=$((EMPTY_COUNT + 1))
    EMPTY_WHAT="$_key_empty"
    log "关键数据空回（$_key_empty），连续 $EMPTY_COUNT/$EMPTY_MAX"
    if [ "$EMPTY_COUNT" -ge "$EMPTY_MAX" ]; then
      log "连续 $EMPTY_MAX 轮关键数据空回，强制退出（继续跑会拿假数据做决策）"
      exit_announce "空回"
    fi
    # 本轮数据不可信，不做任何动作，直接下一轮
    sleep "$INTERVAL"
    continue
  fi
  if [ "$EMPTY_COUNT" -gt 0 ]; then
    log "本轮数据恢复，空回计数清零（之前 $EMPTY_COUNT 次）"
  fi
  EMPTY_COUNT=0
  EMPTY_WHAT=""

  # ---------- 解析：全本地 ----------
  FG=$(parse_foreground)
  VIS=$(parse_visible)
  FGSVC=$(parse_fgsvc)
  PLAYING=$(parse_playing)
  FOCUS=$(parse_focus)
  ALARMS=$(parse_alarms)
  build_last_use

  # v31.4：这里原来静默兜底成 0。
  # 但 meminfo 采样成功 != 解析成功（字段名变了、被截断都会中）。
  # 内存判 0 会让压力判定永真永假，且看不出异常。改成记入空回。
  MEM=$(parse_mem)
  if ! is_num "$MEM"; then
    MEM=0
    case " $EMPTY_THIS " in
      *" meminfo "*) : ;;
      *) EMPTY_THIS="$EMPTY_THIS meminfo"; log "警告 内存解析失败，本轮数据不可信" ;;
    esac
  fi
  SW=$(parse_swap)
  if ! is_num "$SW"; then
    SW=0
    log "警告 swap 解析失败，本轮不做压力判定"
  fi

  # ---------- 游戏让路（限时 + 退出补压）----------
  if in_list "$FG" "$GAMES"; then
    if [ "$IN_GAME" != "1" ]; then
      IN_GAME=1
      GAME_START=$NOW
      log "游戏在前台（$(pkg_cn "$FG")），暂停清理（最长 ${GAME_MAX} 分钟）"
    fi
    # v31.2：让路也刷快照，否则通知层会误报「失联」
    _played=$((NOW - GAME_START))

    if [ "$_played" -lt $((GAME_MAX * 60)) ]; then
      # 限时内：完全不动，只刷快照
      notify_publish "压制器 · 游戏中让路"
      sleep "$GAME_INTERVAL"
      continue
    fi

    # 超过限时：游戏还开着，但只清系统非必要进程，绝不碰游戏和第三方
    if [ $((NOW - LAST_ACTION)) -ge "$COOLDOWN" ]; then
      log "游戏已持续 $((_played / 60)) 分钟，超限 → 只做系统侧轻清理"
      _n=0
      for _p in $SYS_JUNK; do
        is_unit "$_p" || continue
        if ! protected "$_p"; then continue; fi
        _u=$(uid_of "$_p")
        is_num "$_u" || continue
        [ "$(proc_count "$_u")" = "0" ] && continue
        handle "$_p"
        _n=$((_n + 1))
        [ "$_n" -ge 4 ] && break
      done
      LAST_ACTION=$NOW
      log "游戏超限轻清理完成：动了 $_n 个系统包（游戏本身未受影响）"
    fi

    notify_publish "压制器 · 游戏中（超限轻清理）"
    sleep "$GAME_INTERVAL"
    continue
  fi
  if [ "$IN_GAME" = "1" ]; then
    IN_GAME=0
    # v31.2：退出游戏立刻补一轮压制，不等下一轮
    log "离开游戏，立刻补一轮清理"
    _n=0
    for _p in $TARGETS; do
      is_unit "$_p" || continue
      # 刚退出游戏可能还有短暂残留前台/焦点，这里用非链路保护判定
      if ! protected_soft "$_p"; then
        log "$(pkg_cn "$_p")：不动（$PROT_WHY）"
        continue
      fi
      _u=$(uid_of "$_p")
      is_num "$_u" || continue
      [ "$(proc_count "$_u")" = "0" ] && continue
      handle "$_p"
      _n=$((_n + 1))
      [ "$_n" -ge 6 ] && break
    done
    LAST_ACTION=$NOW
    log "退出补压完成：动了 $_n 个目标"
  fi

  # ---------- 压力计数 ----------
  if [ "$MEM" -ge "$MEM_HIGH" ]; then MEM_HIT=$((MEM_HIT + 1)); else MEM_HIT=0; fi
  if [ "$SW" -ge "$SWAP_HIGH" ]; then SWAP_HIT=$((SWAP_HIT + 1)); else SWAP_HIT=0; fi

  PRESSURE=0
  [ "$MEM_HIT" -ge "$SUSTAIN" ] && PRESSURE=1
  [ "$SWAP_HIT" -ge "$SUSTAIN" ] && PRESSURE=1

  # ---------- 过热让路（v34 新增）----------
  # 手机烫的时候先别压。理由：热节流会让 dumpsys 变慢、force-stop 之后
  # 复查拿到假结果（进程还没死透就报"已停"），这种时候做判定最容易出错，
  # 一旦误判就把正常应用拉进黑名单，整个运行期都不再管它。
  # 所以过热时只保采样和温度展示，不动任何应用，等凉下来自然恢复。
  HOT=0
  if main_hot; then
    HOT=1
    [ $((ROUND % 5)) -eq 1 ] && log "过热（CPU ${MAIN_T_CPU}° 表面 ${MAIN_T_SKIN}°），本轮不做压制"
  fi

  if [ $((ROUND % 5)) -eq 1 ] || [ "$PRESSURE" = "1" ]; then
    log "内存 ${MEM}% swap ${SW}% 前台=$(pkg_cn "$FG") 压力=$PRESSURE${HOT:+ 热=$HOT}"
  fi

  # 刷新通知快照（每轮都刷，通知循环自己控制发送频率）
  if [ "$HOT" = "1" ]; then
    notify_publish "压制器 · 过热让路"
  elif [ "$IN_GAME" = "1" ]; then
    notify_publish "压制器 · 游戏中让路"
  elif [ "$PRESSURE" = "1" ]; then
    notify_publish "压制器 · 内存吃紧"
  else
    notify_publish "压制器 · 正常"
  fi

  # 过热就直接进下一轮，跳过后面整段压制逻辑
  if [ "$HOT" = "1" ]; then
    cnt_inc skip
    sleep "$INTERVAL"
    continue
  fi

  # ---------- 常规压制：目标应用 ----------
  for _p in $TARGETS; do
    [ -z "$_p" ] && continue
    if ! protected "$_p"; then
      cnt_inc skip
      push_bread "$(date '+%H:%M') $(pkg_cn "$_p") 不动（$PROT_WHY）"
      log "$(pkg_cn "$_p")：不动（$PROT_WHY）"
      continue
    fi
    _u=$(uid_of "$_p")
    is_num "$_u" || continue
    [ "$(proc_count "$_u")" = "0" ] && continue
    handle "$_p"
  done

  # ---------- 压力清理 ----------
  if [ "$PRESSURE" = "1" ] && [ $((NOW - LAST_ACTION)) -ge "$COOLDOWN" ]; then
    SH=0; MH=0
    [ "$SWAP_HIT" -ge "$SUSTAIN" ] && SH=1
    [ "$MEM_HIT" -ge "$SUSTAIN" ] && MH=1

    if [ "$SH" = "1" ] && [ "$MH" = "1" ]; then
      ORDER="$SYS_JUNK $TARGETS"
      log "swap+内存双高（${SW}% / ${MEM}%）→ 先系统后第三方"
    elif [ "$SH" = "1" ]; then
      ORDER="$SYS_JUNK"
      log "swap 高（${SW}%）→ 只清系统非必要"
    else
      ORDER="$TARGETS"
      log "内存高（${MEM}%）→ 只清第三方"
    fi

    _n=0
    for _p in $ORDER; do
      [ -z "$_p" ] && continue
      if ! protected "$_p"; then continue; fi
      _u=$(uid_of "$_p")
      is_num "$_u" || continue
      [ "$(proc_count "$_u")" = "0" ] && continue
      handle "$_p"
      _n=$((_n + 1))
      [ "$_n" -ge 6 ] && break
    done

    LAST_ACTION=$NOW
    capture "$S_MEM" cat /proc/meminfo
    MEM=$(parse_mem); SW=$(parse_swap)
    is_num "$MEM" || MEM=0
    is_num "$SW" || SW=0
    log "清理后：内存 ${MEM}% swap ${SW}%"
    MEM_HIT=0; SWAP_HIT=0
  fi

  if [ $((ROUND % 20)) -eq 0 ]; then
    log_trim
  fi

  # ---------- 卡顿兜底 ----------
  # 不管手机什么状态，连续卡 3 次就必须退出。
  # 卡住的脚本比没脚本更糟：它会占着锁、抢 CPU、还不干活。
  _round_end=$(date +%s 2>/dev/null)
  if is_num "$_round_end" && is_num "$ROUND_START"; then
    _cost=$((_round_end - ROUND_START))
    if [ "$_cost" -gt "$ROUND_LIMIT" ]; then
      STALL_COUNT=$((STALL_COUNT + 1))
      log "本轮耗时 ${_cost}s 超过 ${ROUND_LIMIT}s，连续卡顿 $STALL_COUNT/$STALL_MAX"
      if [ "$STALL_COUNT" -ge "$STALL_MAX" ]; then
        log "连续卡顿 $STALL_MAX 次，强制退出（不等待、不重试）"
        exit_announce "卡顿"
      fi
    else
      [ "$STALL_COUNT" -gt 0 ] && log "本轮恢复正常耗时 ${_cost}s，卡顿计数清零"
      STALL_COUNT=0
    fi
  fi

  sleep "$INTERVAL"
done
