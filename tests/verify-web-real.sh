#!/usr/bin/env bash
# 真实环境下验证面板二维码与编辑接口（仅本机 WSL）
set -u
BASE=http://127.0.0.1:8090
COOKIE=/tmp/sbweb-cookie
rm -f "$COOKIE" /tmp/realwebqr.png
echo "=== add real config ==="
sb add ss 19450 auto >/tmp/add19450.log 2>&1
echo "add rc=$? $(tail -1 /tmp/add19450.log)"
echo "=== login ==="
# 密码从环境变量读取，避免硬编码泄露。使用前：export SBWEB_TEST_PASSWORD='你的密码'
: "${SBWEB_TEST_PASSWORD:?请先设置 SBWEB_TEST_PASSWORD 环境变量}"
curl -s -c "$COOKIE" -H 'Content-Type: application/json' \
  -d "{\"password\":\"$SBWEB_TEST_PASSWORD\"}" "$BASE/api/login"
echo
echo "=== qr.png ==="
curl -s -b "$COOKIE" "$BASE/api/qr.png?name=ss-19450" -o /tmp/realwebqr.png
echo "bytes=$(wc -c < /tmp/realwebqr.png) type=$(file -b /tmp/realwebqr.png)"
echo "=== url ==="
sb url ss-19450 | head -1
echo "=== change port via API ==="
T=$(curl -s -b "$COOKIE" -H 'Content-Type: application/json' \
  -d '{"args":["ss-19450","port","19451"]}' "$BASE/api/change" | \
  python3 -c 'import sys,json;print(json.load(sys.stdin).get("confirm_token",""))')
echo "token_len=${#T}"
curl -s -b "$COOKIE" -H 'Content-Type: application/json' \
  -d "{\"args\":[\"ss-19450\",\"port\",\"19451\"],\"confirm\":\"$T\"}" "$BASE/api/change"
echo
echo "=== meta after change ==="
python3 -c 'import json;print(json.load(open("/etc/sing-box/meta/ss-19450.json"))["port"])' 2>/dev/null || \
  python3 -c 'import json;print(json.load(open("/etc/sing-box/meta/ss-19451.json"))["port"])'
echo "=== cleanup ==="
for f in /etc/sing-box/meta/ss-1945*.json; do
  [ -e "$f" ] || continue
  t=$(basename "$f" .json)
  sb del "$t" --force >/dev/null 2>&1 || true
  echo "deleted $t"
done
echo "META=$(ls /etc/sing-box/meta/*.json 2>/dev/null | wc -l)"
echo "SVC=$(systemctl is-active sing-box)"
