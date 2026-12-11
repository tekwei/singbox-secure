#!/usr/bin/env bash
# 清理本机 WSL 真实安装目录里的测试配置（仅验证用）
set -u
for f in /etc/sing-box/meta/*.json; do
  [ -e "$f" ] || continue
  t=$(basename "$f" .json)
  echo "CLEAN $t"
  sb del "$t" --force >/dev/null 2>&1 || true
  rm -f "$f" /etc/sing-box/inbounds/"$t".json
done
echo "META=$(ls /etc/sing-box/meta/*.json 2>/dev/null | wc -l)"
echo "SVC=$(systemctl is-active sing-box)"
