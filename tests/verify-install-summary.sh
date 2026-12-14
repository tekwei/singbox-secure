#!/usr/bin/env bash
# verify-install-summary.sh - 安装提示浅绿、IP 自动识别、每次换新端口、内网 IP 入 SAN
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS $1"; }
no(){ FAIL=$((FAIL+1)); echo "FAIL $1"; }

# 1. 语法检查
bash -n "$ROOT/onekey.sh" >/dev/null 2>&1 && ok "onekey.sh 语法正确" || no "onekey.sh 语法错误"
python3 -m py_compile "$ROOT/web/panelinfo.py" "$ROOT/web/public.py" >/dev/null 2>&1 \
  && ok "panelinfo/public Python 语法正确" || no "panelinfo/public Python 语法错误"

# 2. 静态检查：浅绿汇总、自动 IP 写 SAN、每次换新端口
grep -q 'C_SUMMARY=\$.*033\[92m' "$ROOT/onekey.sh" \
  && ok "安装汇总定义浅绿色 ANSI 码" || no "未找到浅绿色 ANSI 码定义"
grep -q 'printf .%s. "\$C_SUMMARY"' "$ROOT/onekey.sh" \
  && ok "安装汇总输出浅绿色前缀" || no "安装汇总未输出浅绿色前缀"
grep -q 'detect_vps_ip' "$ROOT/onekey.sh" \
  && ok "onekey 自动识别 VPS 公网 IP" || no "onekey 缺少公网 IP 识别"
grep -q 'PUB_ARGS+=(--ip "\$DETECTED_IP")' "$ROOT/onekey.sh" \
  && ok "识别到的 IP 写入证书 SAN" || no "识别到的 IP 未写入证书 SAN"
grep -q 'def detect_private_ips' "$ROOT/web/panelinfo.py" \
  && ok "panelinfo 可探测内网 IP" || no "panelinfo 缺少内网 IP 探测"
grep -q 'if lan_ip not in ips' "$ROOT/web/public.py" \
  && ok "签发证书时并入内网 IP" || no "证书未并入内网 IP"
grep -q 'if cand == old_port' "$ROOT/onekey.sh" \
  && ok "随机端口排除上一次端口" || no "随机端口未排除旧端口"
if grep -q '保留原端口' "$ROOT/onekey.sh"; then
  no "仍存在保留原端口逻辑"
else
  ok "已移除保留原端口逻辑"
fi

# 3. 功能检查：抽取汇总段落，验证浅绿色与自动识别 IP 文案
sed -n '/^# ---------- 6\. 汇总（浅绿色显示） ----------/,$p' "$ROOT/onekey.sh" > "$TMP/summary.sh"
export C_SUMMARY=$'\033[92m' C_RESET=$'\033[0m'
export CORE_VER='sing-box version 1.14.9' WEB_PORT=43821 WEB_PASS='Ab3dE7fG'
export WEB_PRIVATE=0 WEB_ALLOW_MODE=0 DETECTED_IP='1.2.3.4' IP_SOURCE='自动识别'
export LAN_IPS='192.168.9.166'
export PUBLIC_ALLOW=()
OUT=$(bash "$TMP/summary.sh")
[[ $OUT == *$'\033[92m'* ]] && ok "汇总实际输出包含浅绿色码" || no "汇总未输出浅绿色码"
[[ $OUT == *$'\033[0m'* ]] && ok "汇总实际输出包含颜色复位" || no "汇总未复位颜色"
[[ $OUT == *'VPS 公网 IP：1.2.3.4（自动识别）'* ]] \
  && ok "汇总显示自动识别的 VPS IP" || no "汇总未显示自动识别 IP"
[[ $OUT == *'局域网 IP：192.168.9.166（已写入证书 SAN）'* ]] \
  && ok "汇总显示内网 IP" || no "汇总未显示内网 IP"
[[ $OUT == *'访问地址：https://1.2.3.4:43821'* ]] \
  && ok "汇总访问地址使用自动识别 IP" || no "汇总访问地址未使用识别 IP"

# 4. 功能检查：web.json 里记录的公网 IP 可被 sb web info 直接显示（无需联网）
cat > "$TMP/web.json" <<'JSON'
{
  "host": "0.0.0.0",
  "port": 43821,
  "tls_cert": "/etc/sing-box/certs/web.crt",
  "tls_key": "/etc/sing-box/certs/web.key",
  "open_access": true,
  "public_ip": "1.2.3.4",
  "private_ips": ["192.168.9.166"]
}
JSON
INFO=$(python3 "$ROOT/web/panelinfo.py" -c "$TMP/web.json" 2>/dev/null)
[[ $INFO == *'VPS 公网 IP：1.2.3.4'* ]] && ok "sb web info 显示已识别 IP" || no "sb web info 未显示已识别 IP"
[[ $INFO == *'局域网 IP：192.168.9.166'* ]] && ok "sb web info 显示内网 IP" || no "sb web info 未显示内网 IP"
[[ $INFO == *'访问地址：https://1.2.3.4:43821'* ]] && ok "sb web info 地址使用已识别 IP" || no "sb web info 地址未使用已识别 IP"

# 5. 功能检查：实际签发证书，确认本机私网 IP 进入 SAN
if command -v openssl >/dev/null 2>&1; then
  printf '%s\n' '{"host":"127.0.0.1","port":43822,"password_hash":"x"}' > "$TMP/san.json"
  SAN_OUT=$(python3 "$ROOT/web/public.py" -c "$TMP/san.json" \
    enable --any --ip 1.2.3.4 --cert-dir "$TMP/certs" 2>&1)
  [[ $SAN_OUT == *'证书 SAN：IP:1.2.3.4'* ]] && ok "公网 IP 进入证书 SAN" || no "公网 IP 未进入证书 SAN"
  LAN_IP=$(PYTHONPATH="$ROOT/web" python3 -c \
    'import panelinfo; a=panelinfo.detect_private_ips(); print(a[0] if a else "")')
  if [[ -n $LAN_IP ]]; then
    [[ $SAN_OUT == *"IP:$LAN_IP"* ]] && ok "内网 IP $LAN_IP 进入证书 SAN" || no "内网 IP 未进入证书 SAN"
    [[ $SAN_OUT == *'局域网 IP（已写入 SAN）'* ]] && ok "public.py 提示内网 IP 已入 SAN" || no "public.py 缺少内网 IP 提示"
  else
    ok "当前环境无内网 IP，跳过 SAN 实测"
  fi
else
  ok "当前环境无 openssl，跳过签发实测"
fi

echo "=== 结果 PASS=$PASS FAIL=$FAIL ==="
(( FAIL==0 )) || exit 1
