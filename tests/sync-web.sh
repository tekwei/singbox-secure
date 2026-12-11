#!/usr/bin/env bash
# 同步 Web 面板文件到真实安装目录（仅本机 WSL 验证用）
set -e
SRC=/mnt/d/workbuddy/singbox-secure/web
DST=/etc/sing-box/web
install -m 0644 "$SRC/server.py" "$DST/server.py"
install -m 0644 "$SRC/qrcode.py" "$DST/qrcode.py"
install -m 0644 "$SRC/index.html" "$DST/index.html"
chown root:singbox "$DST/server.py" "$DST/qrcode.py" "$DST/index.html"
chmod 640 "$DST/server.py" "$DST/qrcode.py" "$DST/index.html"
systemctl restart sb-web
sleep 2
echo "SVC=$(systemctl is-active sb-web)"
curl -s http://127.0.0.1:8090/api/health
echo
curl -s -o /dev/null -w "INDEX=%{http_code} bytes=%{size_download}\n" http://127.0.0.1:8090/
