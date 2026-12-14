#!/usr/bin/env bash
# onekey.sh - 全量一键安装：核心 + CLI + Web 面板 + 服务 + 健康检查，一次跑完
# 一行命令：
#   bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
#   bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
set -euo pipefail

ARCHIVE_URL="https://github.com/tekwei/singbox-secure/archive/5497799.tar.gz"
EXPECT_SB_SHA256="cced3c9670541b9c419e4e28d723aadd15f227bed791b557b09fc3d98db94b2d"
EXPECT_INSTALL_SHA256="9a47f59d301e2feee806d086d8a82158bfacca6e495a5cbff933a9fda4f61e1a"
SBDIR=/etc/sing-box
WEB_CFG="$SBDIR/web.json"
WEB_PORT=8090
RESET_PW=0
WEB_PUBLIC=0
PUBLIC_ALLOW=()
PUBLIC_IP=()
PUBLIC_DOMAIN=()
INSTALL_ARGS=()

log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

while (($#)); do
  case $1 in
    -v|--version)
      shift; [[ -n ${1:-} ]] || die "-v 需要版本号"; INSTALL_ARGS+=(-v "$1") ;;
    --reset-web-password)
      RESET_PW=1 ;;
    --web-public)
      WEB_PUBLIC=1 ;;
    --web-allow)
      shift; [[ -n ${1:-} ]] || die "--web-allow 需要 CIDR"; PUBLIC_ALLOW+=("$1") ;;
    --web-ip)
      shift; [[ -n ${1:-} ]] || die "--web-ip 需要 IP"; PUBLIC_IP+=("$1") ;;
    --web-domain)
      shift; [[ -n ${1:-} ]] || die "--web-domain 需要域名"; PUBLIC_DOMAIN+=("$1") ;;
    -h|--help)
      printf '全量一键安装：核心 + CLI + Web 面板 + systemd 服务 + 健康检查\n'
      printf '用法：bash <(wget -qO- .../onekey.sh) [选项]\n'
      printf '  -v, --version          指定 sing-box 版本（默认 latest）\n'
      printf '  --reset-web-password   即使已有 web.json 也重新生成面板密码\n'
      printf '  --web-public           开启公网 HTTPS 模式（需至少一条 --web-allow）\n'
      printf '  --web-allow CIDR       公网来源白名单，可多次（如 1.2.3.4/32）\n'
      printf '  --web-ip IP            写入证书 SAN 的公网 IP，可多次；缺省自动探测\n'
      printf '  --web-domain DOMAIN    写入证书 SAN 的域名，可多次\n'
      printf '  注意：公网模式为自签证书 + IP 白名单，务必先在云安全组放行面板端口。\n'
      exit 0 ;;
    *) die "未知参数：$1" ;;
  esac
  shift || true
done

# 公网模式参数前置校验（fail-closed，尽早失败）
if (( WEB_PUBLIC )); then
  (( ${#PUBLIC_ALLOW[@]} > 0 )) || die "--web-public 必须至少提供一条 --web-allow CIDR（如 --web-allow 1.2.3.4/32）"
  have openssl || die "公网模式需要 openssl 生成证书（apt install openssl）"
fi

# ---------- 0. 前置检查 + 依赖并行预装 ----------
[[ $(id -u) -eq 0 ]] || die "需要 root：请用 root 登录，或在命令前加 sudo"
have tar        || die "缺少 tar"
have sha256sum  || die "缺少 sha256sum"
if have curl; then DL=curl; elif have wget; then DL=wget; else die "需要 curl 或 wget"; fi

TMP=$(mktemp -d) || die "无法创建临时目录"
trap 'rm -rf "$TMP"' EXIT

# install.sh 需要 openssl/jq，Web 面板需要 python3。
# 把 apt-get update + install 放进后台，与下面的源码包下载并发执行：
# 全新 VPS 上 apt update 常占 5-60 秒，重叠后可省掉这段串行等待。
DEPS=(openssl jq python3)
MISSING=()
for c in "${DEPS[@]}"; do have "$c" || MISSING+=("$c"); done
DEP_PID=""
if ((${#MISSING[@]} > 0)); then
  log "后台安装依赖：${MISSING[*]}（与源码下载并发）"
  (
    # 子 shell 继承父的 EXIT trap；显式清除，避免后台退出时误删父的 TMP
    trap - EXIT
    if have apt-get; then
      apt-get update -qq || exit 1
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING[@]}" ca-certificates >/dev/null 2>&1 || exit 1
    elif have yum; then
      yum install -y -q "${MISSING[@]}" ca-certificates >/dev/null 2>&1 || exit 1
    elif have dnf; then
      dnf install -y -q "${MISSING[@]}" ca-certificates >/dev/null 2>&1 || exit 1
    else
      exit 1
    fi
  ) &
  DEP_PID=$!
fi

# ---------- 1. 下载源码并与依赖安装汇合 ----------
log "1/6 下载并校验源码（固定提交，与依赖安装并发）"
if [[ $DL == curl ]]; then
  curl -fsSL --retry 3 --retry-delay 1 --max-time 180 -o "$TMP/src.tar.gz" "$ARCHIVE_URL" || die "源码下载失败：$ARCHIVE_URL"
else
  wget -q --tries=3 -O "$TMP/src.tar.gz" "$ARCHIVE_URL" || die "源码下载失败：$ARCHIVE_URL"
fi

# 源码已在本地、依赖在后台并行装；此处汇合。
# 包管理器返回非零并不必然致命（如源临时不可用但命令已存在），逐个确认真正需要的命令。
if [[ -n $DEP_PID ]]; then
  if ! wait "$DEP_PID"; then
    for c in "${MISSING[@]}"; do have "$c" || die "依赖安装失败：$c（请手动安装后重试）"; done
  fi
  log "依赖就绪"
fi

tar -xzf "$TMP/src.tar.gz" -C "$TMP" --strip-components=1 || die "源码解压失败"
[[ -f $TMP/sb && -f $TMP/install.sh && -f $TMP/systemd/sb-web.service ]] || die "源码包不完整"
SB_SHA=$(sha256sum "$TMP/sb" | awk '{print $1}')
[[ $SB_SHA == "$EXPECT_SB_SHA256" ]] || die "sb 校验失败（下载可能被篡改）：$SB_SHA"
INS_SHA=$(sha256sum "$TMP/install.sh" | awk '{print $1}')
[[ $INS_SHA == "$EXPECT_INSTALL_SHA256" ]] || die "install.sh 校验失败：$INS_SHA"
log "源码校验通过"

# ---------- 2. 安装核心与 CLI ----------
log "2/6 安装 sing-box 核心与 CLI（install.sh，核心 SHA256 二次校验）"
chmod 0755 "$TMP/install.sh" "$TMP/sb"
if ((${#INSTALL_ARGS[@]})); then
  bash "$TMP/install.sh" "${INSTALL_ARGS[@]}"
else
  bash "$TMP/install.sh"
fi

# ---------- 3. 初始化 Web 面板密码 ----------
log "3/6 初始化 Web 面板密码"
WEB_PASS=""
if [[ -f $WEB_CFG && $RESET_PW -eq 0 ]]; then
  log "web.json 已存在，保留原密码（如需重置加 --reset-web-password）"
else
  # 纯字母数字 20 位，避免特殊字符在复制/输入时出错；用 Python 生成规避管道 SIGPIPE
  WEB_PASS=$(python3 -c 'import secrets,string; a=string.ascii_letters+string.digits; print("".join(secrets.choice(a) for _ in range(20)))')
  [[ ${#WEB_PASS} -ge 12 ]] || die "随机密码生成失败"
  python3 - "$WEB_CFG" "$WEB_PASS" "$WEB_PORT" <<'PY'
import sys, os, json, hashlib, secrets
path, pw, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
salt = secrets.token_hex(16)
iters = 200000
dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), bytes.fromhex(salt), iters)
cfg = {
    "host": "127.0.0.1",
    "port": port,
    "sb_bin": "/usr/local/bin/sb",
    "session_ttl": 3600,
    "max_failed": 5,
    "audit_log": "/var/log/sb-web-audit.log",
    "password_hash": "pbkdf2$%d$%s$%s" % (iters, salt, dk.hex()),
}
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(path, 0o600)
PY
  log "Web 面板密码已生成（20 位随机，仅本次显示）"
fi

# ---------- 4. 安装并启动 systemd 服务 ----------
log "4/6 安装并启动 systemd 服务（sing-box + sb-web）"
install -m 0644 "$TMP/systemd/sb-web.service" /etc/systemd/system/sb-web.service
systemctl daemon-reload
systemctl enable sing-box sb-web >/dev/null 2>&1 || true
systemctl restart sing-box
systemctl restart sb-web

# ---------- 4b. 公网模式（可选）：签发证书 + 写白名单 + 切换绑定 ----------
if (( WEB_PUBLIC )); then
  log "4b/6 配置公网 HTTPS 模式（自签证书 + IP 白名单）"
  PUB_ARGS=(enable)
  for c in "${PUBLIC_ALLOW[@]}"; do PUB_ARGS+=(--allow "$c"); done
  for i in "${PUBLIC_IP[@]}"; do PUB_ARGS+=(--ip "$i"); done
  for d in "${PUBLIC_DOMAIN[@]}"; do PUB_ARGS+=(--domain "$d"); done
  python3 "$SBDIR/web/public.py" -c "$WEB_CFG" "${PUB_ARGS[@]}" \
    || die "公网模式配置失败（服务仍为安全的本机模式，未受影响）"
  systemctl restart sb-web || die "公网模式切换后 sb-web 重启失败"
  sleep 1
  # fail-closed 二次确认：进程必须存活，否则回滚到本机模式
  if [[ $(systemctl is-active sb-web 2>/dev/null || true) != active ]]; then
    log "公网模式启动失败，自动回滚到本机模式"
    python3 "$SBDIR/web/public.py" -c "$WEB_CFG" disable >/dev/null 2>&1 || true
    systemctl restart sb-web >/dev/null 2>&1 || true
    die "公网模式未能启动，已回滚；请检查证书/白名单配置"
  fi
  log "公网 HTTPS 已启用，白名单 ${#PUBLIC_ALLOW[@]} 条"
fi

# ---------- 5. 终检 ----------
log "5/6 终检：版本 / 配置 / 服务 / HTTP"
CORE_VER=$("$SBDIR/bin/sing-box" version | head -1)
"$SBDIR/bin/sing-box" check -c "$SBDIR/config.json" || die "sing-box 配置检查未通过"
for s in sing-box sb-web; do
  st=$(systemctl is-active "$s" 2>/dev/null || true)
  [[ $st == active ]] || die "$s 服务未运行（状态：$st）"
  log "$s = active"
done
OK=0
if (( WEB_PUBLIC )); then
  # 公网模式：本机 HTTPS 自检。证书 SAN 绑定公网 IP，本机 127.0.0.1 名称不匹配，
  # 故此处用 -k 仅跳过本机自检的证书校验；客户端仍须校验证书（自签需导入或跳过）。
  HEALTH_URL="https://127.0.0.1:$WEB_PORT/api/health"
  CURL_TLS=(-k)
else
  HEALTH_URL="http://127.0.0.1:$WEB_PORT/api/health"
  CURL_TLS=()
fi
for _ in $(seq 1 20); do
  if curl -fsS "${CURL_TLS[@]}" --max-time 2 "$HEALTH_URL" >/dev/null 2>&1; then OK=1; break; fi
  sleep 0.5
done
[[ $OK -eq 1 ]] || die "Web 健康检查失败：$HEALTH_URL"
log "健康检查通过"

# ---------- 6. 汇总 ----------
printf '\n========== 安装完成 ==========\n'
printf 'sing-box 版本：%s\n' "$CORE_VER"
printf 'CLI：sb help（数字快捷键 1-29 可直接敲）\n'
if (( WEB_PUBLIC )); then
  PUB_HOST=$(python3 -c 'import json;print(json.load(open("'"$WEB_CFG"'")).get("tls_cert",""))' 2>/dev/null || true)
  printf 'Web 面板：公网 HTTPS（自签证书 + IP 白名单 %d 条）\n' "${#PUBLIC_ALLOW[@]}"
  printf '  证书：%s\n' "$PUB_HOST"
  printf '  白名单：%s\n' "${PUBLIC_ALLOW[*]}"
  printf '  访问：https://你的VPS公网IP:%d  （浏览器会提示自签证书警告，属正常）\n' "$WEB_PORT"
  printf '  提醒：务必在云安全组/防火墙仅放行你自己的 IP 访问 %d 端口\n' "$WEB_PORT"
else
  printf 'Web 面板：http://127.0.0.1:%d\n' "$WEB_PORT"
  printf 'SSH 隧道：ssh -L %d:127.0.0.1:%d root@你的VPS\n' "$WEB_PORT" "$WEB_PORT"
fi
if [[ -n $WEB_PASS ]]; then
  printf '面板密码：%s   <<< 仅显示一次，请立即保存\n' "$WEB_PASS"
else
  printf '面板密码：沿用 web.json 中已设置的密码\n'
fi
printf '================================\n'
