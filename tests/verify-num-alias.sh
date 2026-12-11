#!/usr/bin/env bash
# 验证数字直调：直接敲 1..27 调用命令
set -u
echo "=== link 27 ==="
ls -l /usr/local/bin/27
echo "=== 27 version ==="
27 version; echo "rc=$?"
echo "=== 18 check ==="
18; echo "rc=$?"
echo "=== 15 status (3 lines) ==="
15 | head -n 3; echo "rc=${PIPESTATUS[0]}"
echo "=== 3 add ss 19446 auto ==="
3 19446 auto; echo "rc=$?"
echo "=== 8 url ss-19446 ==="
8 ss-19446; echo "rc=$?"
echo "=== 11 del ss-19446 force ==="
11 ss-19446 --force; echo "rc=$?"
echo "=== bad number 99 ==="
99; echo "rc=$?"
