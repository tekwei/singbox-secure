#!/usr/bin/env bash
# verify-bugfix17.sh - 验证 17 项 BUG 修复（静态+单元，不依赖真实服务）
set -u
ROOT=/mnt/d/workbuddy/singbox-secure
source "$ROOT/lib/common.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS $1"; }
no(){ FAIL=$((FAIL+1)); echo "FAIL $1"; }

echo "=== BUG-08 valid_ipv6 ==="
valid_ipv6 '1::2::3' && no "1::2::3 应拒绝" || ok "非法双::被拒"
valid_ipv6 '::1' && ok "::1 接受" || no "::1 被误拒"
valid_ipv6 '2001:db8::1' && ok "2001:db8::1 接受" || no "正常IPv6被误拒"
valid_ipv6 '::ffff:1.2.3.4' && ok "IPv4-mapped 接受" || no "::ffff:1.2.3.4 被误拒"
valid_ipv4 '1.2.3.4.5' && no "非法IPv4应拒绝" || ok "非法IPv4被拒"

echo "=== BUG-14 valid_domain ==="
valid_domain 'a-.b' && no "a-.b 应拒绝" || ok "a-.b 被拒"
valid_domain 'example.com' && ok "example.com 接受" || no "合法域名被误拒"
valid_domain 'a--b.com' && ok "a--b.com 中间连字符接受" || no "a--b.com 被误拒"

echo "=== BUG-15 前端归一化 ==="
grep -q "parseInt(portChange\[1\],10)" "$ROOT/web/index.html" && ok "前端端口 parseInt" || no "缺少 parseInt"
# 只检查 title 位置（openModal 第一个参数）；body 里的 esc(name) 是正确的（innerHTML 需要转义）
cnt=$(grep -cE "openModal\('[^']*'\s*\+\s*esc\(" "$ROOT/web/index.html" || true)
(( cnt == 0 )) && ok "openModal 标题无二次转义" || no "仍有 $cnt 处 esc(title)"

echo "=== BUG-16 Host 转义 ==="
grep -q "html.escape(self.headers.get(\"Host\"" "$ROOT/web/server.py" && ok "Host 头已转义" || no "Host 未转义"

echo "=== BUG-03 Reality 默认 SNI ==="
grep -q "REALITY_DEFAULT_SNI.*www.microsoft.com" "$ROOT/sb" && ok "CLI Reality 默认站点" || no "CLI 默认未改"
grep -q "sni=\${3:-\$REALITY_DEFAULT_SNI}" "$ROOT/sb" && ok "add reality 用默认 SNI" || no "add 未用默认"

echo "=== BUG-01 install 同文件保护 ==="
cnt=$(grep -cE -- "-ef \\\$[A-Za-z]" "$ROOT/install.sh" || true)
(( cnt >= 5 )) && ok "install 同文件保护 $cnt 处" || no "同文件保护不足: $cnt"

echo "=== BUG-02 端口检查 ==="
grep -q "check_port_available" "$ROOT/lib/common.sh" && grep -q "wait_ports_listening" "$ROOT/lib/config.sh" && ok "端口检查+监听复核存在" || no "BUG-02 修复缺失"

echo "=== BUG-04 写锁 ==="
grep -q "WRITE_LOCK = threading.Lock" "$ROOT/web/server.py" && grep -q "with WRITE_LOCK" "$ROOT/web/server.py" && ok "面板写锁存在" || no "写锁缺失"

echo "=== BUG-06 TLS 每连接握手 ==="
grep -q "def get_request" "$ROOT/web/server.py" && grep -q "tls_ctx.wrap_socket" "$ROOT/web/server.py" && ok "TLS 每连接握手" || no "TLS 仍在 accept 线程"

echo "=== BUG-07 全量哈希 ==="
for f in onekey.sh bootstrap.sh; do
  line=$(grep -c '^.*  sb$' "$ROOT/$f" || true)
  (( line >= 1 )) && ok "$f 含全量清单" || no "$f 清单缺失"
done

echo "=== BUG-09 service_restart 复核 ==="
grep -q "is-active --quiet" "$ROOT/lib/config.sh" && ok "service_restart is-active" || no "缺少 is-active"

echo "=== BUG-10 会话过期 ==="
grep -q "forceLogout" "$ROOT/web/index.html" && grep -q "r.status===401" "$ROOT/web/index.html" && ok "前端 401 跳登录" || no "前端未处理 401"
grep -q "SESSIONS\[tok\] = now + SESSION_TTL" "$ROOT/web/server.py" && ok "服务端滑动续期" || no "无滑动续期"

echo "=== BUG-11 固定密码地雷 ==="
grep -qE 'getenv\("SBWEB_TEST_PASSWORD"\s*,\s*"' "$ROOT/web/init_browser_test.py" && no "仍有默认密码值" || ok "无固定默认密码"
python3 - "$ROOT/web/init_browser_test.py" <<'PY'
import subprocess,sys,os
env=dict(os.environ);env.pop("SBWEB_TEST_PASSWORD",None)
r=subprocess.run([sys.executable,sys.argv[1]],env=env,capture_output=True,text=True)
assert r.returncode!=0 and "SBWEB_TEST_PASSWORD" in (r.stderr+r.stdout), r
print("PASS 无环境变量时拒绝运行")
PY
[ $? -eq 0 ] && PASS=$((PASS+1)) || { FAIL=$((FAIL+1)); echo "FAIL 无环境变量运行检查"; }

echo "=== BUG-12 证书到期 ==="
grep -q "remaining < 30" "$ROOT/lib/protocols.sh" && grep -q "cert_expiry_warn" "$ROOT/sb" && ok "证书到期检测+告警" || no "证书检测缺失"

echo "=== BUG-13 审计轮转 ==="
grep -q "AUDIT_MAX" "$ROOT/web/server.py" && grep -q "len(FAILED) > 10000" "$ROOT/web/server.py" && ok "审计轮转+FAILED上限" || no "BUG-13 缺失"

echo "=== BUG-17 备份 ID ==="
grep -q "mktemp -d \"\$BDIR/\$ts.XXXXXX\"" "$ROOT/lib/common.sh" && ok "备份 mktemp -d" || no "备份 ID 未改"

echo "=== 密码 8 位 ==="
grep -q "len(pw) < 8" "$ROOT/web/setup.py" && ok "setup.py 8 位" || no "setup.py 位数未改"
grep -q "至少 8 位" "$ROOT/INSTALL.md" && ok "INSTALL 文档 8 位" || no "文档未改"

echo ""
echo "=== 结果: PASS=$PASS FAIL=$FAIL ==="
(( FAIL==0 )) || exit 1
