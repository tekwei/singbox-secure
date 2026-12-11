#!/usr/bin/env bash
# 安装/修复数字直调快捷入口（1..29 -> sb）。供 install.sh 复用与本地验证。
set -euo pipefail
SRC=${1:-/mnt/d/workbuddy/singbox-secure/sb}
install -m 0755 "$SRC" /usr/local/bin/sb
for n in $(seq 1 29); do
  ln -sfn sb "/usr/local/bin/$n"
done
echo "links=$(ls /usr/local/bin/[0-9]* 2>/dev/null | wc -l)"
