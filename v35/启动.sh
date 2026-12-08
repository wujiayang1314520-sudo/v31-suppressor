#!/system/bin/sh
# ============================================================
# v35 一键启动
# ============================================================
# 这个文件放在 DSH-Go/v35/ 下，双击或 sh 运行即可。
# 它会先把脚本复制到可执行位置，再启动。
# ============================================================

SRC=$(dirname "$0")
DEST=/data/local/tmp/v35

echo "从 $SRC 复制到 $DEST ..."
rm -rf "$DEST" 2>/dev/null
mkdir -p "$DEST" 2>/dev/null

for d in lib probes modules bin; do
  mkdir -p "$DEST/$d" 2>/dev/null
  cp -f "$SRC/$d"/*.sh "$DEST/$d/" 2>/dev/null
done

chmod -R 777 "$DEST" 2>/dev/null

echo "启动中..."
sh "$DEST/bin/start.sh" start

echo ""
echo "查看状态：sh $DEST/modules/sender.sh show"
