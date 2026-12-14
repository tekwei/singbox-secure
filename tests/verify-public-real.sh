#!/usr/bin/env bash
# 公网模式真实环境验证：本机 HTTP / 公网 HTTPS / fail-closed / 文案替换 / Secure Cookie
# 在 WSL Ubuntu 下运行；全部使用临时目录，不触碰系统安装。
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
WEB="$TMP/web"
PORT=18443
mkdir -p "$WEB"
cp "$HERE/web/server.py" "$HERE/web/public.py" "$HERE/web/qrcode.py" "$HERE/web/index.html" "$WEB/"

PY=python3
ok()  { printf 'PASS  %s\n' "$1"; }
bad() { printf 'FAIL  %s  %s\n' "$1" "${2:-}"; exit 1; }

# 已知密码 TestPass123456 的 PBKDF2 哈希
PW_HASH=$($PY - <<'PY'
import hashlib, secrets
salt='0123456789abcdef'
dk=hashlib.pbkdf2_hmac('sha256', b'TestPass123456', bytes.fromhex(salt), 200000).hex()
print('pbkdf2$200000$%s$%s'%(salt,dk))
PY
)
CFG="$WEB/web.json"
$PY - "$CFG" "$PW_HASH" <<'PY'
import sys,json
json.dump({"host":"127.0.0.1","port":int(18443),"password_hash":sys.argv[2],
           "audit_log":"/tmp/sb-web-verify-audit.log","max_failed":5},
          open(sys.argv[1],"w"))
PY

wait_http() {
  local url=$1 i
  for i in $(seq 1 30); do
    curl -fsS -k --max-time 1 "$url" >/dev/null 2>&1 && return 0
    sleep 0.3
  done
  return 1
}

echo "=== 1. 本机模式 HTTP ==="
$PY "$WEB/server.py" -c "$CFG" >"$TMP/local.log" 2>&1 &
PID=$!
wait_http "http://127.0.0.1:$PORT/api/health" || { cat "$TMP/local.log"; bad "本机 HTTP 未启动"; }
ok "本机 HTTP 健康检查 200"
kill $PID 2>/dev/null || true; wait $PID 2>/dev/null || true

echo "=== 2. 公网配置（自签证书 + 白名单）==="
$PY "$WEB/public.py" -c "$CFG" enable \
  --allow 127.0.0.0/8 --ip 127.0.0.1 --cert-dir "$TMP/certs" --port "$PORT" >"$TMP/pubcfg.log" 2>&1 \
  || { cat "$TMP/pubcfg.log"; bad "public.py enable 失败"; }
grep -q '"host": "0.0.0.0"' "$CFG" || bad "host 未切换为 0.0.0.0"
grep -q 'allow_cidrs' "$CFG" || bad "白名单未写入"
ok "公网配置写入（host=0.0.0.0 + 白名单 + 证书）"

echo "=== 3. 公网模式 HTTPS ==="
$PY "$WEB/server.py" -c "$CFG" >"$TMP/pub.log" 2>&1 &
PID=$!
if ! wait_http "https://127.0.0.1:$PORT/api/health"; then
  cat "$TMP/pub.log"; bad "公网 HTTPS 未启动"
fi
ok "公网 HTTPS 健康检查 200"
grep -q "安全提示：公网模式已启用" "$TMP/pub.log" || bad "缺少公网模式启动提示"

# 首页文案替换
curl -fsS -k "https://127.0.0.1:$PORT/" -o "$TMP/page.html"
if grep -q "SSH TUNNEL REQUIRED" "$TMP/page.html"; then bad "首页仍显示 SSH TUNNEL 文案"; fi
if ! grep -q "IP ALLOWLIST" "$TMP/page.html"; then
  echo "--- 页面匹配诊断 ---"
  grep -o "SSH TUNNEL REQUIRED\|SSH TUNNEL\|IP ALLOWLIST\|PUBLIC HTTPS\|LOCAL ONLY\|127.0.0.1:8090" "$TMP/page.html" | sort | uniq -c || true
  echo "--- 服务日志 ---"; cat "$TMP/pub.log"
  bad "首页未显示 IP ALLOWLIST"
fi
ok "公网首页文案已替换（不再显示 127.0.0.1）"

# 登录 + Secure Cookie
HDRS=$(curl -fsS -k -D - -o /dev/null -X POST \
  -H 'Content-Type: application/json' \
  -d '{"password":"TestPass123456"}' "https://127.0.0.1:$PORT/api/login")
echo "$HDRS" | grep -qi "Set-Cookie:.*Secure" || bad "Cookie 未带 Secure"
echo "$HDRS" | grep -qi "Strict-Transport-Security" || bad "缺少 HSTS 头"
ok "HTTPS 登录成功 + Secure Cookie + HSTS"
kill $PID 2>/dev/null || true; wait $PID 2>/dev/null || true

echo "=== 4. fail-closed：缺白名单必须拒绝启动 ==="
cp "$CFG" "$CFG.bad"
$PY - "$CFG.bad" <<'PY'
import sys,json
p=sys.argv[1]; c=json.load(open(p)); c.pop('allow_cidrs',None); json.dump(c,open(p,'w'))
PY
set +e
$PY "$WEB/server.py" -c "$CFG.bad" >"$TMP/fail.log" 2>&1
RC=$?
set -e
[[ $RC -ne 0 ]] || bad "缺白名单竟启动成功"
grep -q "拒绝启动公网模式" "$TMP/fail.log" || bad "缺少拒绝启动提示"
ok "缺白名单时拒绝启动（fail-closed）"

echo "=== 5. 收回本机模式 ==="
$PY "$WEB/public.py" -c "$CFG" disable >/dev/null 2>&1
grep -q '"host": "127.0.0.1"' "$CFG" || bad "disable 未收回 127.0.0.1"
ok "public.py disable 收回本机模式"

echo
echo "公网模式真实验证：全部通过"
