# v35 在这里 → [v35/](./v35/)

从 v35 开始，脚本不再是单个文件，而是拆成了文件夹结构。

为什么拆：v34 是 1700 行单体，改一处要看半天，而且全局变量互相覆盖
出过好几次事故。v35 拆成探头 / 模块 / 中转站 / 启动器四层，
每块可以单独跑、单独换、单独测。

## 快速看

| 想干什么 | 看哪里 |
|---------|--------|
| 直接启动 | [v35/bin/start.sh](./v35/bin/start.sh) |
| 中转站（九密钥） | [v35/bin/hub.sh](./v35/bin/hub.sh) |
| 采集逻辑 | [v35/probes/](./v35/probes/) |
| 判断逻辑 | [v35/modules/](./v35/modules/) |
| 完整说明 | [v35/README.md](./v35/README.md) |

## 一句话上手

```sh
# 把 v35 整个目录推到手机
adb push v35 /data/local/tmp/v35
adb shell chmod -R 777 /data/local/tmp/v35

# 启动
adb shell sh /data/local/tmp/v35/bin/start.sh start

# 停止
adb shell sh /data/local/tmp/v35/bin/start.sh stop
```

## 前几版还在

v32 / v33 / v34 是单文件版，仍然在当前目录下：

- `v32_main.sh`
- `v33_main.sh`
- `v34_main.sh`

它们和 v35 **共用同一个全局锁** `/data/local/tmp/.dsh_lock`，
不会同时跑两个（同一个应用被两套逻辑抢着压会打架）。
