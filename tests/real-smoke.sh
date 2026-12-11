#!/usr/bin/env bash
# 在 WSL Ubuntu 中对真实安装做端到端冒烟测试
set -uo pipefail

echo '=== 服务与核心 ==='
printf 'service: '; systemctl is-active sing-box
/etc/sing-box/bin/sing-box version | head -1
sb status

echo '=== 配置校验 ==='
sb check

echo '=== 权限基线 ==='
stat -c '%A %U:%G %n' /etc/sing-box /etc/sing-box/config.json /etc/sing-box/bin/sing-box /usr/local/bin/sb
getcap /etc/sing-box/bin/sing-box || true

echo '=== systemd 加固 ==='
systemctl show sing-box -p User -p Group -p AmbientCapabilities -p NoNewPrivileges -p ProtectSystem

echo '=== CLI 增删端口 ==='
sb add ss 18388 auto
sb check
printf 'url: '; sb url ss-18388
sb info ss
sb del ss-18388 --force
sb check

echo '=== 冒烟完成 ==='
