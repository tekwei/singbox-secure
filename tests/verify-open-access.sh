#!/usr/bin/env bash
# verify-open-access.sh - 验证公网开放模式（任意 IP）+ 随机端口 + 密码不落明文
# 用临时目录 + 高端口，不触碰真实安装。在 WSL/Linux 下运行。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
WEB="$TMP/web"
mkdir -p "$WEB"
cp "$ROOT"/web/{server.py,public.py,panelinfo.py,qrcode.py,index.html} "$WEB/"

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); printf 'PASS  %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$1"; }

# 随机端口（20000-60000），避开占用
PORT=$(python3 - <<'PY'
import socket, secrets
for _ in range(200):
    p = secrets.randbelow(40001) + 20000
    try:
        s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
        s.bind(("0.0.0.0",p)); s.close(); print(p); break
    except OSError: continue
PY
)
[[ -n $PORT ]] && pass "随机端口分配：$PORT" || { fail "随机端口分配失败"; exit 1; }

PW="OpenAccessTest2026xyz"
PH=$(python3 -c 'import hashlib;s="0123456789abcdef";print("pbkdf2$200000$"+s+"$"+hashlib.pbkdf2_hmac("sha256",b"'"$PW"'",bytes.fromhex(s),200000).hex())')
python3 - "$WEB/web.json" "$PH" "$PORT" <<'PY'
import sys,json
json.dump({"host":"127.0.0.1","port":int(sys.argv[3]),"password_hash":sys.argv[2],
           "sb_bin":"/usr/local/bin/sb","audit_log":sys.argv[1]+".audit"},open(sys.argv[1],"w"))
PY

# 开启开放模式：--any，无白名单
python3 "$WEB/public.py" -c "$WEB/web.json" enable --any --ip 127.0.0.1 --cert-dir "$TMP/certs" --port "$PORT" >/dev/null 2>&1 \
  && pass "public.py --any 开启开放模式" || fail "public.py --any 失败"
python3 -c 'import json;c=json.load(open("'"$WEB"'/web.json"));assert c["open_access"] is True and "allow_cidrs" not in c' \
  && pass "配置写入 open_access=true 且无白名单" || fail "配置写入错误"

# fail-closed：去掉证书应拒绝启动
cp "$WEB/web.json" "$TMP/web.json.bak"
python3 -c 'import json;p="'"$WEB"'/web.json";c=json.load(open(p));c.pop("tls_cert");json.dump(c,open(p,"w"))'
python3 "$WEB/server.py" -c "$WEB/web.json" >"$TMP/fail.log" 2>&1 && fail "缺证书竟启动成功" || pass "开放模式缺证书拒绝启动（fail-closed）"
cp "$TMP/web.json.bak" "$WEB/web.json"

# 启动 HTTPS 服务
python3 "$WEB/server.py" -c "$WEB/web.json" >"$TMP/server.log" 2>&1 & SPID=$!
for _ in $(seq 1 20); do
  curl -fsS -k "https://127.0.0.1:$PORT/api/health" >/dev/null 2>&1 && break
  sleep 0.3
done

# 健康检查
curl -fsS -k "https://127.0.0.1:$PORT/api/health" | grep -q '"ok"\|status\|healthy' \
  && pass "HTTPS 健康检查可用" || fail "HTTPS 健康检查失败"

# 任意来源：用非回环源 IP 连接（本机绑定 127.0.0.1 作为源，模拟外部地址不可行；
# 改为直接验证 acl_ok 逻辑：TLS 模式下 open_access=true 时 ip_allowed(任意) 为真）
python3 - "$WEB" <<'PY'
import sys, os
sys.path.insert(0, sys.argv[1])
os.environ['SB_TEST']='1'
import server
server.CFG={'open_access':True}
server.TLS_ENABLED=True
assert server.ip_allowed('8.8.8.8')
assert server.ip_allowed('203.0.113.9')
print('ACL OPEN OK')
PY
[[ $? -eq 0 ]] && pass "开放模式放行任意来源 IP" || fail "开放模式 ACL 判定失败"

# 首页文案：显示 ANY SOURCE
curl -fsS -k -o "$TMP/index.html" "https://127.0.0.1:$PORT/"
grep -q "ANY SOURCE" "$TMP/index.html" \
  && pass "首页显示 ANY SOURCE 文案" || fail "首页文案未切换"

# 登录 + 查看信息（密码不落明文，panelinfo 只显示地址/端口）
curl -fsS -k -c "$TMP/cookie" -H 'Content-Type: application/json' \
  -d '{"password":"'"$PW"'"}' "https://127.0.0.1:$PORT/api/login" >/dev/null \
  && pass "开放模式密码登录成功" || fail "密码登录失败"
INFO=$(python3 "$WEB/panelinfo.py" -c "$WEB/web.json")
printf '%s\n' "$INFO" | grep -q "访问地址" \
  && pass "panelinfo 可查看地址与端口" || fail "panelinfo 查看地址失败"
printf '%s\n' "$INFO" | grep -q "$PW" \
  && fail "panelinfo 竟显示明文密码" || pass "panelinfo 不显示明文密码"
printf '%s\n' "$INFO" | grep -q "无法查看" \
  && pass "panelinfo 提示密码无法查看/需重置" || fail "panelinfo 缺少重置提示"
[[ ! -e "$TMP/web.pass" ]] \
  && pass "未生成 web.pass 明文文件" || fail "仍存在 web.pass 明文文件"

kill "$SPID" 2>/dev/null || true
wait "$SPID" 2>/dev/null || true
printf '\n结果：%d PASS / %d FAIL\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
