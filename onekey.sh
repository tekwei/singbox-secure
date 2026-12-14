#!/usr/bin/env bash
# onekey.sh - 全量一键安装：核心 + CLI + Web 面板 + 服务 + 健康检查，一次跑完
# 一行命令：
#   bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
#   bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
set -euo pipefail

ARCHIVE_URL="https://github.com/tekwei/singbox-secure/archive/8690f87b453d8e910e93b3a4b1ae4eda72f067de.tar.gz"
EXPECT_SB_SHA256="5910b71868f4d4558208003bf9ae3c1e91b36ad43b6d3ed04420af028bbf709c"
EXPECT_INSTALL_SHA256="8948ee8bb22f49cd41d5d45b947b5be9fbd8614f03e5b1f979bf3953e15df4e7"
SBDIR=/etc/sing-box
WEB_CFG="$SBDIR/web.json"
WEB_PORT=0          # 0=首次安装随机分配（20000-60000），已有配置则保留
RESET_PW=0
WEB_PRIVATE=0       # 退回本机 127.0.0.1 模式（默认公网开放）
WEB_ALLOW_MODE=0    # 给了 --web-allow 则用白名单模式，否则任意来源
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
      # 兼容旧参数：默认已是公网开放模式，此开关保留为显式声明
      ;;
    --web-private)
      WEB_PRIVATE=1 ;;
    --web-port)
      shift; [[ -n ${1:-} && $1 =~ ^[0-9]+$ ]] || die "--web-port 需要端口号"; WEB_PORT=$1 ;;
    --web-allow)
      shift; [[ -n ${1:-} ]] || die "--web-allow 需要 CIDR"; PUBLIC_ALLOW+=("$1"); WEB_ALLOW_MODE=1 ;;
    --web-ip)
      shift; [[ -n ${1:-} ]] || die "--web-ip 需要 IP"; PUBLIC_IP+=("$1") ;;
    --web-domain)
      shift; [[ -n ${1:-} ]] || die "--web-domain 需要域名"; PUBLIC_DOMAIN+=("$1") ;;
    -h|--help)
      printf '全量一键安装：核心 + CLI + Web 面板 + systemd 服务 + 健康检查\n'
      printf '用法：bash <(wget -qO- .../onekey.sh) [选项]\n'
      printf '  -v, --version          指定 sing-box 版本（默认 latest）\n'
      printf '  --reset-web-password   重置面板密码为 8 位随机（旧密码立即失效，新密码仅显示一次）\n'
      printf '  --web-port PORT        指定面板端口（默认首次安装随机 20000-60000）\n'
      printf '  --web-private          退回本机模式 127.0.0.1:PORT（默认公网任意 IP 可访问）\n'
      printf '  --web-allow CIDR       改用 IP 白名单模式，可多次（如 1.2.3.4/32）\n'
      printf '  --web-ip IP            写入证书 SAN 的公网 IP，可多次；缺省自动探测\n'
      printf '  --web-domain DOMAIN    写入证书 SAN 的域名，可多次\n'
      printf '  默认：公网 HTTPS + 任意 IP 可访问（自签证书），端口随机；\n'
      printf '  面板密码 8 位随机，仅安装时显示一次，不落盘、之后无法查看；忘记请用 --reset-web-password 重置。\n'
      printf '  查看地址/端口：sb web info（或管理菜单 30）。\n'
      printf '  安全提醒：面板对全网开放，密码是唯一防线，务必在云安全组限制端口来源。\n'
      exit 0 ;;
    *) die "未知参数：$1" ;;
  esac
  shift || true
done

# 参数前置校验（尽早失败）
(( WEB_PRIVATE == 0 )) && have openssl || {
  (( WEB_PRIVATE )) || die "默认公网模式需要 openssl 生成证书（apt install openssl，或改用 --web-private 本机模式）"
}
if (( WEB_PRIVATE && WEB_ALLOW_MODE )); then
  die "--web-private 与 --web-allow 冲突：本机模式无公网白名单"
fi
if (( WEB_PORT != 0 )) && (( WEB_PORT < 1024 || WEB_PORT > 65535 )); then
  die "--web-port 需在 1024-65535 之间"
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
# 修复（审查 BUG-07）：原只校验 sb 与 install.sh，lib/*.sh、web/*.py、systemd/*
# 可被同包替换而校验全过，给用户"已做完整性校验"的错误安全感。改为内嵌全量
# 清单（安装器自身是信任根，不依赖从同一包下载的校验文件），逐个校验所有会被
# root 执行/加载的运行时文件。
cat > "$TMP/.expected-sha256" <<'SUMS'
91b14c270d909b213d7877b69e416509478f4c5660b965878ee44d50848c9372  sb
05317b2e3104b44c2f9f9312c6dde5b77dfbcbdae8c717dc4d66bbd074b3d392  install.sh
e8a7eeefeb49de89beeb57657b7257bebd942fcf15d4cbf02421150c1557d9f6  lib/common.sh
27e83515c70d394840e745926864b27388faf5603fe6ee58aba50ce9af5ce2c0  lib/config.sh
1ba4db43dc2226711a8857766e57107218b2f37d090756e539213033bcdd31ef  lib/protocols.sh
d162dc7f45bc3f9b04ab9f1c6e7b71c07e1e5416e90bbce8a8e2c78e3b1b167d  web/server.py
5374b701dbc128b26776ebdaab0558d61cca58d7499207776d7495838796ae53  web/setup.py
1a41bc68f7ced8177fa745450193f9e2ed0bc86d47a8f70460c3f658ffb5ec12  web/public.py
92886eb8b41aa63376dbe81169e2e79ef23a888794bbea0d9a510a1b54255b61  web/panelinfo.py
a2d6d31a3e14517089b915cd2cfb639b1ced4d221d50521dc624c7995888a7c4  web/qrcode.py
67725ff29face98f2d8f0473ce60b9c47be004195bed600fa81a63020ee38ee7  web/index.html
de221df993fbb43dab914312b26b0e09958479372c053aa997ec9ae71465d090  systemd/sing-box.service
ca694fcee41924caa2bafbb71d8070f56afe91897addc89da64c4cf9390c4dac  systemd/sb-web.service
SUMS
( cd "$TMP" && sha256sum -c .expected-sha256 ) || die "源码完整性校验失败（存在被篡改的文件，已拒绝安装）"
rm -f "$TMP/.expected-sha256"
SB_SHA=$(sha256sum "$TMP/sb" | awk '{print $1}')
[[ $SB_SHA == "$EXPECT_SB_SHA256" ]] || die "sb 校验失败（下载可能被篡改）：$SB_SHA"
INS_SHA=$(sha256sum "$TMP/install.sh" | awk '{print $1}')
[[ $INS_SHA == "$EXPECT_INSTALL_SHA256" ]] || die "install.sh 校验失败：$INS_SHA"
log "源码校验通过（全量 13 个运行时文件）"

# ---------- 2. 安装核心与 CLI ----------
log "2/6 安装 sing-box 核心与 CLI（install.sh，核心 SHA256 二次校验）"
chmod 0755 "$TMP/install.sh" "$TMP/sb"
if ((${#INSTALL_ARGS[@]})); then
  bash "$TMP/install.sh" "${INSTALL_ARGS[@]}"
else
  bash "$TMP/install.sh"
fi

# ---------- 3. 初始化 Web 面板密码与端口 ----------
log "3/6 初始化 Web 面板密码与端口"
WEB_PASS=""

# 迁移：删除旧版本遗留的明文密码文件，确保密码不落盘
OLD_PASS_FILE="$SBDIR/web.pass"
if [[ -e $OLD_PASS_FILE ]]; then
  rm -f "$OLD_PASS_FILE" && log "已清理旧版本遗留的明文密码文件 web.pass"
fi

# 已有配置时保留原端口（幂等），除非用户用 --web-port 显式指定。
if [[ -f $WEB_CFG ]] && (( WEB_PORT == 0 )); then
  OLD_PORT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("port",8090))' "$WEB_CFG" 2>/dev/null || echo 8090)
  [[ $OLD_PORT =~ ^[0-9]+$ ]] && WEB_PORT=$OLD_PORT
fi

if [[ -f $WEB_CFG && $RESET_PW -eq 0 ]]; then
  # 密码只以 PBKDF2 哈希存于 web.json，从不落明文；哈希无法反推，故重跑无密码可显示。
  log "web.json 已存在，保留原密码与端口 $WEB_PORT（原密码不留存，忘记请加 --reset-web-password 重置）"
else
  # 生成 8 位随机密码、分配可用随机端口、写 web.json（仅哈希）。
  # 密码经 stdout 传回 shell，仅在本次安装输出一次；不写任何文件、不进审计、不进 HTTP。
  GEN_OUT=$(python3 - "$WEB_CFG" "$WEB_PORT" <<'PY'
import sys, os, json, hashlib, secrets, string, socket
path, want_port = sys.argv[1], int(sys.argv[2])
pw = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(8))
if want_port == 0:
    port = None
    for _ in range(200):
        cand = secrets.randbelow(40001) + 20000   # 20000-60000，避开常用端口与特权端口
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("0.0.0.0", cand))
            s.close()
            port = cand
            break
        except OSError:
            continue
    if port is None:
        raise SystemExit("无法分配随机端口")
else:
    port = want_port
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
d = os.path.dirname(path)
os.makedirs(d, exist_ok=True)
with open(path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(path, 0o600)
# stdout 第一行端口、第二行密码；密码不写文件，只在本次安装显示一次
print(port)
print(pw)
PY
) || die "面板密码/端口初始化失败"
  WEB_PORT=$(printf '%s\n' "$GEN_OUT" | sed -n '1p')
  WEB_PASS=$(printf '%s\n' "$GEN_OUT" | sed -n '2p')
  [[ $WEB_PORT =~ ^[0-9]+$ ]] || die "随机端口分配失败"
  [[ ${#WEB_PASS} -eq 8 ]] || die "面板密码生成失败（应为 8 位）"
  log "Web 面板密码已生成（8 位随机，仅本次显示）；端口 $WEB_PORT"
fi

# ---------- 4. 安装并启动 systemd 服务 ----------
log "4/6 安装并启动 systemd 服务（sing-box + sb-web）"
install -m 0644 "$TMP/systemd/sb-web.service" /etc/systemd/system/sb-web.service
systemctl daemon-reload
systemctl enable sing-box sb-web >/dev/null 2>&1 || true
systemctl restart sing-box
systemctl restart sb-web

# ---------- 4b. 公网模式（默认）：签发证书 + 任意来源/白名单 + 切换绑定 ----------
if (( WEB_PRIVATE == 0 )); then
  if (( WEB_ALLOW_MODE )); then
    log "4b/6 配置公网 HTTPS（自签证书 + IP 白名单 ${#PUBLIC_ALLOW[@]} 条）"
  else
    log "4b/6 配置公网 HTTPS（自签证书 + 任意 IP 可访问）"
  fi
  PUB_ARGS=(enable --port "$WEB_PORT")
  if (( WEB_ALLOW_MODE )); then
    for c in "${PUBLIC_ALLOW[@]}"; do PUB_ARGS+=(--allow "$c"); done
  else
    PUB_ARGS+=(--any)
  fi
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
    die "公网模式未能启动，已回滚；请检查证书/端口配置"
  fi
  if (( WEB_ALLOW_MODE )); then
    log "公网 HTTPS 已启用，白名单 ${#PUBLIC_ALLOW[@]} 条，端口 $WEB_PORT"
  else
    log "公网 HTTPS 已启用，任意 IP 可访问，端口 $WEB_PORT（请务必在云安全组限制来源）"
  fi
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
if (( WEB_PRIVATE == 0 )); then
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
PUB_IP=$(python3 "$SBDIR/web/panelinfo.py" 2>/dev/null | sed -n 's/^  访问地址：//p' | head -1)
printf '\n========== 安装完成 ==========\n'
printf 'sing-box 版本：%s\n' "$CORE_VER"
printf 'CLI：sb help（数字快捷键 1-30 可直接敲）\n'
if (( WEB_PRIVATE == 0 )); then
  if (( WEB_ALLOW_MODE )); then
    printf 'Web 面板：公网 HTTPS（自签证书 + IP 白名单 %d 条）\n' "${#PUBLIC_ALLOW[@]}"
    printf '  白名单：%s\n' "${PUBLIC_ALLOW[*]}"
  else
    printf 'Web 面板：公网 HTTPS（自签证书 + 任意 IP 可访问）\n'
  fi
  printf '  面板端口：%s\n' "$WEB_PORT"
  printf '  访问地址：%s\n' "${PUB_IP:-https://你的VPS公网IP:$WEB_PORT}"
  printf '  浏览器会提示自签证书警告，属正常，继续访问即可\n'
  printf '  【安全提醒】面板对全网开放，密码是唯一防线！\n'
  printf '  请在云安全组/防火墙限制 %s/tcp 的来源 IP（强烈建议）\n' "$WEB_PORT"
else
  printf 'Web 面板：本机 HTTP\n'
  printf '  面板端口：%s\n' "$WEB_PORT"
  printf '  访问地址：http://127.0.0.1:%s\n' "$WEB_PORT"
  printf '  SSH 隧道：ssh -L %d:127.0.0.1:%d root@你的VPS\n' "$WEB_PORT" "$WEB_PORT"
fi
if [[ -n $WEB_PASS ]]; then
  printf '  面板密码：%s\n' "$WEB_PASS"
  printf '  【重要】密码只显示这一次，不落盘、之后无法查看，请立即保存！\n'
else
  printf '  面板密码：沿用原密码（不留存；忘记请加 --reset-web-password 重置）\n'
fi
printf '查看面板地址/端口：sb web info  或管理菜单输入 30\n'
printf '================================\n'
