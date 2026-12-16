#!/usr/bin/env bash
# verify-server-ip.sh - server_ip() 绝不能把私网 IP 写进分享链接
# 覆盖：web.json public_ip 优先、多端点探测、拒绝私网、失败时显式报错。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PASS=0 FAIL=0
ok(){ PASS=$((PASS+1)); printf 'PASS %s\n' "$*"; }
no(){ FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }

echo "=== 1. 静态检查 ==="
grep -q 'json.load(open(sys.argv\[1\]' "$ROOT/sb" \
  && ok "读取 web.json 的 public_ip（安装时已持久化）" || no "未读取 web.json public_ip"
grep -q 'api.ipify.org' "$ROOT/sb" && grep -q 'icanhazip.com' "$ROOT/sb" \
  && ok "多端点探测公网 IP" || no "缺少多端点探测"
grep -q 'a.is_global and not a.is_private' "$ROOT/sb" \
  && ok "校验公网 IPv4、拒绝私网" || no "未拒绝私网地址"
# 关键回归：旧的危险回退 hostname -I | awk 必须消失
if grep -q 'hostname -I 2>/dev/null | awk' "$ROOT/sb"; then
  no "旧的私网回退 hostname -I 仍存在"
else
  ok "已移除 hostname -I 私网回退"
fi
grep -q '请用 --ip 或显式指定公网 IP' "$ROOT/sb" \
  && ok "失败时提示显式指定公网 IP" || no "失败提示文案缺失"

echo "=== 2. 抽取 server_ip 函数做功能测试 ==="
# 抽取 server_ip() 定义到独立脚本，注入 die / have_cmd / SELF 桩。
TMP=$(mktemp -d /tmp/srvip.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
sed -n '/^server_ip() {/,/^}/p' "$ROOT/sb" > "$TMP/fn.sh"
cat > "$TMP/harness.sh" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
die(){ echo "DIE:$*" >&2; exit 3; }
have_cmd(){ command -v "$1" >/dev/null 2>&1; }
source "$1/fn.sh"
server_ip
EOS
chmod +x "$TMP/harness.sh"

# -- 场景 A：web.json 有公网 IP，直接返回（无需联网；用假 python3 确保不走探测分支）
mkdir -p "$TMP/shim" "$TMP/se"
cat > "$TMP/web.json" <<'JSON'
{"public_ip": "123.52.38.204"}
JSON
# 真 python3 可用；web.json 命中即返回，不会执行第二个 python 探测
SELF="$TMP" bash -c '
  die(){ echo "DIE:$*" >&2; exit 3; }
  have_cmd(){ command -v "$1" >/dev/null 2>&1; }
  SELF="'"$TMP"'"
  source "'"$TMP"'/fn.sh"
  server_ip
' > "$TMP/outA" 2>&1
[[ $(cat "$TMP/outA") == "123.52.38.204" ]] \
  && ok "web.json 公网 IP 优先返回" || no "未优先返回 web.json IP：$(cat "$TMP/outA")"

# -- 场景 B：web.json 是私网 IP，必须忽略，绝不返回私网
cat > "$TMP/web.json" <<'JSON'
{"public_ip": "192.168.9.166"}
JSON
# 用假 python3 让探测分支固定返回公网 8.8.4.4，验证私网被跳过
cat > "$TMP/shim/python3" <<'PY'
#!/usr/bin/env bash
cat <<'EOF'
203.0.113.77
EOF
PY
chmod +x "$TMP/shim/python3"
SELF="$TMP" PATH="$TMP/shim:$PATH" bash -c '
  die(){ echo "DIE:$*" >&2; exit 3; }
  have_cmd(){ command -v "$1" >/dev/null 2>&1; }
  SELF="'"$TMP"'"
  source "'"$TMP"'/fn.sh"
  server_ip
' > "$TMP/outB" 2>&1
[[ $(cat "$TMP/outB") != *192.168* ]] \
  && ok "私网 IP 未被写入结果" || no "私网 IP 泄漏到结果：$(cat "$TMP/outB")"

# -- 场景 C：无 web.json + 无 python3 → 报错要求显式指定（不回退私网）
rm -f "$TMP/web.json"
cat > "$TMP/shim2" <<'EOS'
#!/usr/bin/env bash
# 让 python3 不可见：仅保留非 python 的基础命令
EOS
# 用一个只有 curl 没有 python3 的 PATH 目录
mkdir -p "$TMP/minpath"
for c in bash cat sed awk grep; do
  p=$(command -v "$c" 2>/dev/null) && cp "$p" "$TMP/minpath/$c" 2>/dev/null || true
done
# 直接验证：python3 缺失且无 web.json 时，server_ip 走 die（用受控函数覆盖 have_cmd）
SELF="$TMP" bash -c '
  die(){ echo "DIE:$*" >&2; exit 3; }
  have_cmd(){ return 1; }   # 模拟无 python3
  SELF="'"$TMP"'"
  source "'"$TMP"'/fn.sh"
  server_ip
' > "$TMP/outC" 2>&1
rc=$?
[[ $rc -eq 3 && $(cat "$TMP/outC") == DIE:*显式指定* ]] \
  && ok "无法识别公网时报错要求显式指定（不回退私网）" || no "失败处理不正确 rc=$rc: $(cat "$TMP/outC")"

echo "=== 结果 PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
