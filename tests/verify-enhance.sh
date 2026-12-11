#!/usr/bin/env bash
# 验证 28/29 编号与交互式菜单（真实 Linux）
set -u
echo "=== 28 gen ==="
28 ss 31234 auto > /tmp/gen.out 2>/tmp/gen.err
echo "rc=$? err=$(tail -1 /tmp/gen.err)"
jq -c '{type:.inbound.type,protocol:.meta.protocol}' /tmp/gen.out 2>&1 | head -1
echo "=== gen 不落盘 ==="
echo "meta=$(ls /etc/sing-box/meta/ss-31234.json 2>/dev/null || echo none)"
echo "=== 29 bin run (expect reject) ==="
29 run -c /etc/sing-box/config.json 2>&1 | tail -1
echo "=== 29 bin check ==="
29 check -c /etc/sing-box/config.json 2>&1 | tail -1
echo "=== interactive menu (TTY, enter immediately) ==="
printf '\n' | script -qec "sb" /dev/null | sed -n '1,6p'
echo "=== links ==="
ls /usr/local/bin/[0-9]* | wc -l
