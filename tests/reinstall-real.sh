#!/usr/bin/env bash
# 本机 WSL 完整重装（此前真实环境被卸载，仅验证用）
set -e
SRC=/mnt/d/workbuddy/singbox-secure
timeout 300 bash "$SRC/install.sh" -v v1.14.8
echo "--- sb ---"
ls -l /usr/local/bin/sb
echo "--- web init ---"
# 密码从环境变量读取，避免硬编码泄露。使用前：export SBWEB_TEST_PASSWORD='你的密码'
: "${SBWEB_TEST_PASSWORD:?请先设置 SBWEB_TEST_PASSWORD 环境变量}"
export SBWEB_TEST_PASSWORD
python3 "$SRC/web/init_browser_test.py"
echo "--- web unit ---"
install -m 0644 "$SRC/systemd/sb-web.service" /etc/systemd/system/sb-web.service
systemctl daemon-reload
systemctl enable --now sb-web >/dev/null 2>&1 || true
systemctl restart sb-web
sleep 2
echo "SINGBOX=$(systemctl is-active sing-box)"
echo "SBWEB=$(systemctl is-active sb-web)"
curl -s http://127.0.0.1:8090/api/health
echo
