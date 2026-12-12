# v32-suppressor

安卓后台压制脚本。一条 sh 脚本，不用 root，靠 adb 通道干活。

对着 vivo / 部分国产 ROM 的后台乱象写的：系统预装应用互相拉起、内存被吃、掉电快。它做的事很简单——**认出谁在乱跑，然后收拾它**，但每一步都留了退路。

## 版本

| 版本 | 文件 | 说明 |
|---|---|---|
| v39 | [v39/](v39/) | **最新**。进程 5→2，调度器 + 看门狗；压制两级；内存按点击频率挑人；WorkBuddy 护命 |
| v36 | [v36/](v36/) | 判定/护命合并 |
| v35 | [v35/](v35/) | 采集合并成一个进程 |
| v34 | [v34_main.sh](v34_main.sh) | |
| v33 | [v33_main.sh](v33_main.sh) | |
| v32 | [v32_main.sh](v32_main.sh) | |

## 它做什么

| 能力 | 说明 |
|---|---|
| **白名单保护** | 七道判定：永不动名单 / 可见窗口 / 前台 / 刚用过 / 正在放音 / 持有音频焦点 / 有闹钟在等 / 在前台服务 |
| **压力清理** | 内存或 swap 连续两轮超阈值才动手，清完立刻复测，没降下来就换目标 |
| **游戏让路** | 游戏在前台时最长让 40 分钟，超限只清系统侧非必要进程，绝不碰游戏本身；退出游戏当轮立刻补一轮清理 |
| **卡顿兜底** | 单轮超过 90 秒算卡一次，连续 3 次强制退出。卡住的脚本比没脚本更糟——占着锁、抢 CPU、还不干活 |
| **空回兜底** | 关键采样连续 3 轮取回空值就退出。数据一空，前台判定全失效，所有包都会被判成"不在前台"，保护链形同虚设 |
| **体面退出** | 不管卡顿还是空回退出，都先写停止快照、推 bigtext 通知、隔 3 秒再推一条独立提醒。不会被误认为"还在跑" |
| **共享 uid 防护** | 国产 ROM 里很多 `com.vivo.*` 和 systemui 同 uid，强杀会连带把系统带走。启动时建受保护 uid 集合，命中就跳过，一个 `am` 命令都不发 |
| **状态通知** | 每 3 秒刷一次通知，内存条、swap 条、前台应用、轮数、最近干了什么 |
| **控制端口** | 不用 nc、不用 FIFO，走命令文件。任何能往文件写一行字的终端都能操作 |

## 三条底线

写这个脚本的过程中踩过坑，所以定了三条不能破的线：

1. **不写不可恢复的状态。** 比如 `appops set START_FOREGROUND deny`——那会让直播、导航、后台上传永久失效，而且事后查不出来是谁干的。这类操作一律不做。
2. **不对每个包单独发远程命令。** 一次 `dumpsys activity services` 要十几秒，几十个包串起来能把主循环卡死几分钟。全部改成一次采集、本地解析。
3. **不做全局 `deviceidle force-idle`。** 那是核弹，会连带影响所有应用。

## 用法

```sh
# 拷到手机
adb push v32_main.sh /data/local/tmp/
adb shell chmod 755 /data/local/tmp/v32_main.sh

# 启动（必须脱离 adb 会话，否则 adb 断开时脚本会被带走）
adb shell 'sh -c "(nohup setsid sh /data/local/tmp/v32_main.sh >/dev/null 2>&1 &)"'

# 看状态
adb shell cat /data/local/tmp/.dsh_v32/notify_state.txt
adb shell tail -20 /data/local/tmp/.dsh_v32/main.log
```

## 配置

改脚本开头那几个变量就行，不用碰主体逻辑。

```sh
NEVER="..."              # 永远不动的包
EXTRA_KEEP=""            # 你自己的应用，空格或换行分隔
TARGETS="..."            # 平时要压的第三方
SYS_JUNK="..."           # 系统侧非必要进程
GAMES="..."              # 游戏包名，在前台时让路

INTERVAL=30              # 主循环间隔（秒）
IDLE_GUARD=180           # 最近交互保护窗口（秒）
SUSTAIN=2                # 连续几轮超阈值才动手
MEM_HIGH=80              # 内存阈值 %
SWAP_HIGH=82             # swap 阈值 %
GAME_MAX=40              # 游戏让路最长多少分钟
ROUND_LIMIT=90           # 单轮耗时上限，超了算卡一次
STALL_MAX=3              # 连续卡几次强制退出
EMPTY_MAX=3              # 连续几轮关键数据空回就强制退出
```

`EXTRA_KEEP` 也可以从环境变量传：

```sh
EXTRA_KEEP="com.example.myapp com.example.another" sh v32_main.sh
```

## 控制端口

不用联网、不用 IPC，就是个文件。

```sh
# 发指令（必须带换行）
echo "add com.example.app" > /data/local/tmp/.dsh_v32/ctl_cmd

# 看结果
cat /data/local/tmp/.dsh_v32/ctl_result
```

可用命令：`ping` / `list` / `add <包名>` / `del <包名>` / `status`

脚本要求命令文件以换行结尾才认，避免读到写了一半的行；单条上限 512 字节。

## 前提

- 有 adb 通道：无线调试 / Shizuku / USB 任选
- Android 8 以上（用了 `dumpsys` 的几个子命令和 `appops`）
- 不需要 root

没 root 的话某些操作会静默失败（比如 `am set-standby-bucket` 改别人的档位），脚本会跳过并记日志，不会卡住。

## 已知限制

- **冻结问题。** 部分 ROM 的 `cached_apps_freezer` 会把长时间后台的进程整个冻住，网络请求挂着不动。脚本本身不受影响（它在 shell 层跑），但被它托管的 GUI 应用会看起来"卡住了"。
- **厂商差异。** `dumpsys` 的输出格式各家不一样，`parse_*` 那几个函数是按 vivo 的格式调的。别的品牌可能需要微调。
- **不主动装包。** 只对已安装的应用做压制，不拉活、不冻结包。

## 日志

```
$STATE/main.log        主日志，超过 1200 行自动截断
$STATE/actions.log     每个动作一行：时间 动作 包名 结果
$STATE/notify_state.txt  通知快照，五行
$STATE/cnt_kill        累计清理次数
```

`$STATE` 默认 `/data/local/tmp/.dsh_v32`，可以用 `DSH_STATE` 环境变量改。

## 许可

MIT

## 更新记录

### v32（2026-12-08）

**新增**

- **空回兜底**：`activity` 连续 3 轮取回空值就强制退出（`EMPTY_MAX`）。
  数据一空，前台判定全失效，所有包都会被判成"不在前台"，保护链形同虚设。这时继续跑比停下来危险得多。
- **体面退出**：不管卡顿还是空回退出，都先写停止快照 → 推 bigtext 通知 → 隔 3 秒再推一条独立提醒。
  原来直接 `exit`，通知栏还挂着上一次的正常状态，看着像还在干活。
- **退出红点提醒**：任何退出方式（卡顿、空回、收到 kill、异常）都会在通知栏留下
  `🔴 脚本已退出 / 🔴 尽快排查问题 🔴`。用 emoji 而不是真红色，是因为
  `cmd notification post` 的通道被系统钉成 `shell_cmd`，`-I` 指定图标不生效、
  ANSI 转义只被当普通字符显示——两样都实测过。
- **前台变化立即刷新**：不再等那 3 秒节拍。前台包名一变，通知立刻跟上。

**修复**

- **（高危）八进制陷阱**：`date '+%H'` 在 08/09 点返回带前导零的 `08`/`09`，
  直接进 `$(( ))` 会被当八进制而报 `value too great for base`，`_midnight` 变空，
  **跨午夜保护整段失效**。每天 8–10 点、每分第 8/9 秒都会中招。
  注意 `$((10#$x))` 是 bash 扩展、`dash` 不认，所以改成去掉前导零。
- **（高危）appops 只设一半**：`cmd appops set pkg OP1 ignore OP2 ignore` 只生效第一个。
  真机实测：设前 `RUN_ANY_IN_BACKGROUND=default`，设完还是 `default`，但 `rc=0`——看着成功，实际只设一半。
  改成两条分开设 + 回读确认。

### v31

七道保护判定、压力清理、游戏限时让路、卡顿强制退出、共享 uid 防护、命令文件控制端口。
