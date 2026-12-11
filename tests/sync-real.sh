#!/usr/bin/env bash
# 同步项目脚本到真实安装目录（仅本机 WSL 验证用）
set -e
SRC=/mnt/d/workbuddy/singbox-secure
install -m 0755 "$SRC/sb" /usr/local/bin/sb
for f in "$SRC"/lib/*.sh; do
  install -m 0644 "$f" "/etc/sing-box/lib/$(basename "$f")"
done
install -m 0755 "$SRC/install.sh" /etc/sing-box/install.sh
for n in $(seq 1 29); do ln -sfn sb "/usr/local/bin/$n"; done
echo "SYNCED libs=$(ls /etc/sing-box/lib/*.sh | wc -l) links=$(ls /usr/local/bin/[0-9]* | wc -l)"
