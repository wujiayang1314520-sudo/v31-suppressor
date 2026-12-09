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
