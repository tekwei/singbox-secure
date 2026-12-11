#!/usr/bin/env bash
# onekey.sh - 全量一键安装：核心 + CLI + Web 面板 + 服务 + 健康检查，一次跑完
# 一行命令：
#   bash <(wget -qO- https://raw.githubusercontent.com/tekwei/singbox-secure/main/onekey.sh)
#   bash <(curl -fsSL https://raw.githubusercontent.com/tekwei/singbox-secure/main/onekey.sh)
set -euo pipefail

ARCHIVE_URL="https://github.com/tekwei/singbox-secure/archive/b90fa7f.tar.gz"
EXPECT_SB_SHA256="490d16698afac91626961e23b081091b4cfeeb216f1aba7ea424cbb1ee172a3e"
EXPECT_INSTALL_SHA256="f2443334d88c22aff9c9b7f1975f986ba8da64ba042eda2334b0b85fb9af1966"
SBDIR=/etc/sing-box
WEB_CFG="$SBDIR/web.json"
WEB_PORT=8090
RESET_PW=0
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
    -h|--help)
      printf '全量一键安装：核心 + CLI + Web 面板 + systemd 服务 + 健康检查\n'
      printf '用法：bash <(wget -qO- .../onekey.sh) [-v v1.14.9] [--reset-web-password]\n'
      printf '  -v, --version          指定 sing-box 版本（默认 latest）\n'
      printf '  --reset-web-password   即使已有 web.json 也重新生成面板密码\n'
      exit 0 ;;
    *) die "未知参数：$1" ;;
  esac
  shift || true
done

# ---------- 0. 前置检查 ----------
[[ $(id -u) -eq 0 ]] || die "需要 root：请用 root 登录，或在命令前加 sudo"
have tar        || die "缺少 tar"
have sha256sum  || die "缺少 sha256sum"
have python3    || die "缺少 python3（Web 面板依赖）"
if have curl; then DL=curl; elif have wget; then DL=wget; else die "需要 curl 或 wget"; fi

TMP=$(mktemp -d) || die "无法创建临时目录"
trap 'rm -rf "$TMP"' EXIT

# ---------- 1. 下载并校验源码 ----------
log "1/6 下载并校验源码（固定提交 b90fa7f）"
if [[ $DL == curl ]]; then
  curl -fsSL --retry 2 --max-time 120 -o "$TMP/src.tar.gz" "$ARCHIVE_URL" || die "源码下载失败：$ARCHIVE_URL"
else
  wget -qO "$TMP/src.tar.gz" "$ARCHIVE_URL" || die "源码下载失败：$ARCHIVE_URL"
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
for _ in $(seq 1 20); do
  if curl -fsS --max-time 2 "http://127.0.0.1:$WEB_PORT/api/health" >/dev/null 2>&1; then OK=1; break; fi
  sleep 0.5
done
[[ $OK -eq 1 ]] || die "Web 健康检查失败：http://127.0.0.1:$WEB_PORT/api/health"
log "健康检查通过"

# ---------- 6. 汇总 ----------
printf '\n========== 安装完成 ==========\n'
printf 'sing-box 版本：%s\n' "$CORE_VER"
printf 'CLI：sb help（数字快捷键 1-29 可直接敲）\n'
printf 'Web 面板：http://127.0.0.1:%d\n' "$WEB_PORT"
if [[ -n $WEB_PASS ]]; then
  printf '面板密码：%s   <<< 仅显示一次，请立即保存\n' "$WEB_PASS"
else
  printf '面板密码：沿用 web.json 中已设置的密码\n'
fi
printf 'SSH 隧道：ssh -L %d:127.0.0.1:%d root@你的VPS\n' "$WEB_PORT" "$WEB_PORT"
printf '================================\n'
