#!/system/bin/sh
# ============================================================
# v39 验证脚本
# ============================================================
# 用法：在 adb shell 里跑
#   sh /data/local/tmp/verify.sh
# ============================================================

W=/data/local/tmp/probe_work
echo "现在: $(date '+%H:%M:%S')"
echo ""

echo "=== 1. 常驻进程（应为 2）==="
ps -A -o ARGS 2>/dev/null | grep "data/local/tmp/v36" | grep -v grep \
  | grep -vE "probe_|decide.sh|enforce.sh|press.sh|pdd_killer|dsh_guard.sh|sender.sh|tempscript|memguard"
echo ""

echo "=== 2. 数据新鲜度 ==="
_now=$(date +%s)
for f in foreground.txt apps.txt mem.txt memguard.txt press.txt dsh_alive.txt wb_guard.txt freq.txt; do
  _t=$(stat -c %Y "$W/$f" 2>/dev/null)
  if [ -n "$_t" ]; then
    _age=$((_now - _t))
    printf '%-18s %3d秒前\n' "$f" "$_age"
  else
    printf '%-18s 不存在\n' "$f"
  fi
done
echo ""

echo "=== 3. 看门狗 ==="
cat "$W/watchdog.txt" 2>/dev/null
echo ""

echo "=== 4. 护命 ==="
cat "$W/dsh_alive.txt" 2>/dev/null
cat "$W/wb_guard.txt" 2>/dev/null
echo ""

echo "=== 5. 内存守护 ==="
cat "$W/memguard.txt" 2>/dev/null
echo ""

echo "=== 6. 压制执行 ==="
cat "$W/press.txt" 2>/dev/null
echo ""

echo "=== 7. 最近动作 ==="
tail -10 "$W/press.log" 2>/dev/null
