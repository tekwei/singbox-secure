#!/usr/bin/env bash
# install.sh - 安全优先的 sing-box 安装器
# 特性：GitHub API digest 校验 SHA256、非 root 运行、最小 capability、幂等升级
set -euo pipefail

VERSION=1.0.0
SBDIR=/etc/sing-box
BIN=$SBDIR/bin/sing-box
UNIT=/etc/systemd/system/sing-box.service
RUN_USER=singbox
API=https://api.github.com/repos/SagerNet/sing-box/releases
SELFDIR=$(cd "$(dirname "$0")" && pwd)
UPDATE_ONLY=0
PIN_VER=""
OFFLINE_TARBALL=""

while (($#)); do
  case $1 in
    -v|--version)
      shift; PIN_VER=${1:-}
      [[ -n $PIN_VER ]] || { printf 'ERROR: -v 需要版本号\n' >&2; exit 1; } ;;
    --tarball)
      shift; OFFLINE_TARBALL=${1:-}
      [[ -n $OFFLINE_TARBALL ]] || { printf 'ERROR: --tarball 需要路径\n' >&2; exit 1; } ;;
    --update) UPDATE_ONLY=1 ;;
    -h|--help)
      printf '用法：bash install.sh [-v v1.14.8] [--update] [--tarball /path/to.tar.gz]\n'
      exit 0 ;;
    *) printf 'ERROR: 未知参数 %s\n' "$1" >&2; exit 1 ;;
  esac
  shift || true
done

UID_NUM=$(id -u); [[ $UID_NUM -eq 0 ]] || { printf 'ERROR: 需要 root\n' >&2; exit 1; }
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
# 复用统一的权限基线，避免安装器与 CLI 各写一套导致服务账号无权访问
[[ -f $SELFDIR/lib/common.sh ]] || die "缺少 $SELFDIR/lib/common.sh"
source "$SELFDIR/lib/common.sh"

# ---------- 1. 环境检测 ----------
[[ -f /etc/os-release ]] || die "无法识别系统"
. /etc/os-release
case ${ID:-} in
  ubuntu|debian|centos|rocky|almalinux|fedora|rhel) ;;
  *) log "WARN: 未测试的系统 ${ID:-unknown}" ;;
esac

arch=$(uname -m)
case $arch in
  x86_64|amd64) A=amd64 ;;
  aarch64|arm64) A=arm64 ;;
  *) die "不支持的架构：$arch（仅 amd64 / arm64）" ;;
esac

log "系统：$PRETTY_NAME / 架构：$A / 模式：$([[ $UPDATE_ONLY == 1 ]] && echo update || echo install)"

# ---------- 2. 依赖 ----------
missing=()
for c in curl openssl tar jq; do have "$c" || missing+=("$c"); done
if ((${#missing[@]})); then
  log "安装缺少的依赖：${missing[*]}"
  if have apt-get; then
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" ca-certificates >/dev/null
  elif have yum; then
    yum install -y -q "${missing[@]}" ca-certificates >/dev/null
  elif have dnf; then
    dnf install -y -q "${missing[@]}" ca-certificates >/dev/null
  else
    die "无法自动安装依赖，请手动安装：${missing[*]}"
  fi
fi

# ---------- 3. 运行用户 ----------
if ! id -u "$RUN_USER" >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin "$RUN_USER" 2>/dev/null \
    || useradd --system --no-create-home --shell /sbin/nologin "$RUN_USER"
  log "已创建系统用户 $RUN_USER（无登录 shell）"
fi

# ---------- 4. 获取版本与资产校验值 ----------
if [[ -z $PIN_VER ]]; then
  meta=$(curl -fsSL --max-time 20 "$API/latest") || die "无法获取最新版本信息"
  VER=$(printf '%s' "$meta" | jq -r .tag_name)
else
  VER=$PIN_VER
  meta=$(curl -fsSL --max-time 20 "$API/tags/$VER") || die "无法获取版本 $VER 信息"
fi
[[ $VER =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "版本号非法：$VER"
NUM=${VER#v}

# 从 GitHub API 的 asset.digest 取 SHA256（HTTPS + API，避免明文校验文件被替换）
if [[ -n $OFFLINE_TARBALL ]]; then
  [[ -f $OFFLINE_TARBALL ]] || die "离线包不存在：$OFFLINE_TARBALL"
  TARBALL=$OFFLINE_TARBALL
  EXPECT=$(curl -fsSL --max-time 20 "$API/tags/$VER" | jq -r --arg n "$(basename "$TARBALL")" '.assets[]|select(.name==$n)|.digest' | cut -d: -f2)
  [[ $EXPECT =~ ^[0-9a-f]{64}$ ]] || die "离线包 $VER 在 GitHub 资产中找不到合法 SHA256，无法校验"
else
  asset=$(printf '%s' "$meta" | jq -r --arg n "sing-box-$NUM-linux-$A-glibc.tar.gz" \
    '.assets[]|select(.name==$n)|.name')
  [[ -z $asset ]] && asset=$(printf '%s' "$meta" | jq -r --arg n "sing-box-$NUM-linux-$A.tar.gz" \
    '.assets[]|select(.name==$n)|.name')
  [[ -n $asset ]] || die "版本 $VER 没有 $A 的构建资产"
  EXPECT=$(printf '%s' "$meta" | jq -r --arg n "$asset" '.assets[]|select(.name==$n)|.digest' | cut -d: -f2)
  [[ $EXPECT =~ ^[0-9a-f]{64}$ ]] || die "未获取到合法 SHA256 校验值"
  URL="https://github.com/SagerNet/sing-box/releases/download/$VER/$asset"
  TARBALL="$SBDIR/.tmp/$asset"
fi

log "目标版本：$VER / 包：$(basename "$TARBALL")"

# ---------- 5. 下载与校验 ----------
mkdir -p "$SBDIR/.tmp" "$SBDIR/bin" "$SBDIR/inbounds" "$SBDIR/meta" \
         "$SBDIR/backups" "$SBDIR/certs" "$SBDIR/logs"
chmod 700 "$SBDIR"

if [[ -z $OFFLINE_TARBALL ]]; then
  # GitHub release 资产支持 Range：写 .part 断点续传，弱网中断后重跑可从断点继续，
  # 不再从头下载十几 MB。成功后原子重命名；服务器不支持 Range 时回退整包下载。
  PART="$TARBALL.part"
  if ! curl -fL --retry 3 --retry-delay 1 --max-time 300 -C - -o "$PART" "$URL"; then
    rm -f "$PART"
    curl -fL --retry 3 --retry-delay 1 --max-time 300 -o "$PART" "$URL" || die "下载失败：$URL"
  fi
  mv -f "$PART" "$TARBALL"
fi
ACTUAL=$(sha256sum "$TARBALL" | awk '{print $1}')
[[ $ACTUAL == "$EXPECT" ]] || die "SHA256 校验失败！期望 $EXPECT 实际 $ACTUAL（已拒绝安装）"
log "SHA256 校验通过：$ACTUAL"

# ---------- 6. 解压安装核心 ----------
EXDIR="$SBDIR/.tmp/extract-$NUM"
rm -rf "$EXDIR"; mkdir -p "$EXDIR"
tar -xzf "$TARBALL" -C "$EXDIR" || die "解压失败"
src=$(find "$EXDIR" -type f -name sing-box -perm -u+x | head -1)
[[ -n $src ]] || die "压缩包内找不到 sing-box 可执行文件"

if [[ -x $BIN ]]; then
  cp -p "$BIN" "$SBDIR/backups/sing-box.prev" 2>/dev/null || true
fi
install -m 0755 "$src" "$BIN"
# setcap 放在 harden_permissions 之后（见第 7 步末尾）：chown root:root 会清掉 capability，
# 过早 setcap 是无效的。systemd 的 AmbientCapabilities 也能绑定低端口，作为兜底。
"$BIN" version || die "核心无法运行"
log "核心已安装：$("$BIN" version | head -1)"

# ---------- 7. 首次初始化 ----------
if [[ ! -f $SBDIR/config.json ]]; then
  printf '{\n "log": {"level":"info","output":"stdout"},\n "inbounds": [],\n "outbounds":[{"type":"direct","tag":"direct"}]\n}\n' \
    > "$SBDIR/config.json"
fi

mkdir -p "$SBDIR/lib" "$SBDIR/web"
# 修复（审查 P1）：sb update 以 $SBDIR/install.sh 运行时 SELFDIR=/etc/sing-box，
# 必须先把 sb 落地到 $SBDIR，否则下一步从 $SELFDIR/sb 安装会找不到源文件而中断，
# 造成"二进制已换、脚本没换"的半更新状态。
[[ -f $SELFDIR/sb ]] || die "缺少 $SELFDIR/sb（源码目录不完整）"
# 修复（审查 BUG-01）：sb update 原地执行时 SELFDIR==SBDIR，GNU install 对同一
# inode 报 "are the same file" 并返回 1，在 set -e 下中断更新，造成半更新状态。
# 用 -ef 判断同一文件，相同则跳过，仅复制到真正不同的目标。
[[ $SELFDIR/sb -ef $SBDIR/sb ]] || install -m 0755 "$SELFDIR/sb" "$SBDIR/sb"
install -m 0755 "$SELFDIR/sb" /usr/local/bin/sb
# 数字直调快捷入口：1..30 均指向 sb，直接敲数字即可调用（无需输入 sb）。
for n in $(seq 1 30); do
  ln -sfn sb "/usr/local/bin/$n"
done
for f in "$SELFDIR"/lib/*.sh; do
  dst="$SBDIR/lib/$(basename "$f")"
  [[ $f -ef $dst ]] || install -m 0644 "$f" "$dst"
done
[[ $SELFDIR/install.sh -ef $SBDIR/install.sh ]] || install -m 0755 "$SELFDIR/install.sh" "$SBDIR/install.sh"
if [[ -f $SELFDIR/systemd/sing-box.service ]]; then
  mkdir -p "$SBDIR/systemd"
  usrc=$SELFDIR/systemd/sing-box.service; udst=$SBDIR/systemd/sing-box.service
  [[ $usrc -ef $udst ]] || install -m 0644 "$usrc" "$udst"
fi
# Web 面板（需 Python3）；test_*.py 与 init_*.py 仅用于开发/本地演示，不部署到服务器
# （init_browser_test.py 带固定演示密码，留在生产目录等于留了一个一键重置密码的脚本）
if have python3; then
  for f in "$SELFDIR"/web/*.py "$SELFDIR"/web/index.html; do
    [[ -f $f ]] || continue
    n=$(basename "$f")
    [[ $n == test_* || $n == init_* ]] && continue
    wdst="$SBDIR/web/$n"
    [[ $f -ef $wdst ]] || install -m 0644 "$f" "$wdst"
  done
  log "Web 面板已安装到 $SBDIR/web（运行 sb web setup 初始化密码）"
else
  log "WARN: 未检测到 python3，跳过 Web 面板安装"
fi

# ---------- 8. 权限收紧 ----------
# 统一交给 harden_permissions：SBDIR 750 root:singbox（可穿越），
# config 640 root:singbox，私钥 640，其余敏感目录 700 root。
harden_permissions

# chown 已完成，此时 setcap 才不会被清掉（修复审查 P3：原先 setcap 在 chown 之前，能力被清空）
setcap cap_net_bind_service+ep "$BIN" 2>/dev/null \
  || log "WARN: setcap 失败（systemd AmbientCapabilities 仍可绑定低端口）"

# ---------- 9. systemd ----------
if [[ -f /etc/sing-box/systemd/sing-box.service ]]; then
  UNIT_SRC=/etc/sing-box/systemd/sing-box.service
elif [[ -f $SELFDIR/systemd/sing-box.service ]]; then
  UNIT_SRC=$SELFDIR/systemd/sing-box.service
else
  UNIT_SRC=""
fi
if [[ -n $UNIT_SRC ]]; then
  install -m 0644 "$UNIT_SRC" "$UNIT"
else
  cat > "$UNIT" <<'EOF'
[Unit]
Description=sing-box service
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=singbox
Group=singbox
ExecStart=/etc/sing-box/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
[Install]
WantedBy=multi-user.target
EOF
fi

if "$BIN" check -c "$SBDIR/config.json" >/dev/null 2>&1; then
  systemctl daemon-reload
  systemctl enable sing-box >/dev/null 2>&1 || true
  systemctl restart sing-box
  log "服务已启动"
else
  log "WARN: 当前配置未通过 check，服务未启动（可修复后再 start）"
fi

# ---------- 10. 清理 ----------
rm -rf "$EXDIR" "$SBDIR/.tmp"/aw.* "$SBDIR/.tmp"/cfg.* "$SBDIR/.tmp"/ch.* "$SBDIR/.tmp"/cm.* "$SBDIR/.tmp"/meta.* "$SBDIR/.tmp"/in.* "$SBDIR/.tmp"/sing-box-*.tar.gz "$SBDIR/.tmp"/*.part 2>/dev/null || true
printf '\n安装完成。版本 %s。执行 sb help 查看命令。\n' "$VER"
