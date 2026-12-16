#!/usr/bin/env bash
# bootstrap.sh - 一行命令安装入口
# 用法：bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/bootstrap.sh)
# 作用：下载固定提交的源码包，校验核心脚本 SHA256，然后调用真正的 install.sh
set -euo pipefail

ARCHIVE_URL="https://github.com/tekwei/singbox-secure/archive/2b1765cfb97de0430c8f1a3b45d8e8fc681176fd.tar.gz"
EXPECT_SB_SHA256="3ececeba6848d4d7c8b68d8862638c49034b51f6246e7b80643ba91e59177a06"
EXPECT_INSTALL_SHA256="05317b2e3104b44c2f9f9312c6dde5b77dfbcbdae8c717dc4d66bbd074b3d392"

TMP=""
cleanup() { [[ -n "$TMP" ]] && rm -rf "$TMP"; }
trap cleanup EXIT

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# 1. 下载源码包（优先 curl，回退 wget），同时后台预装 install.sh 需要的依赖
command -v curl >/dev/null 2>&1 && HAVE_CURL=1 || HAVE_CURL=0
command -v wget >/dev/null 2>&1 && HAVE_WGET=1 || HAVE_WGET=0
(( HAVE_CURL || HAVE_WGET )) || die "需要 curl 或 wget 其中之一"

TMP=$(mktemp -d) || die "无法创建临时目录"

# install.sh 必需 openssl 与 jq；后台装、与源码下载并发，省掉 apt update 的串行等待。
# 这里不装 python3：bootstrap 只交付核心 CLI，Web 面板在 install.sh 中按 python3 是否存在可选安装。
DEPS=(openssl jq)
MISSING=()
for c in "${DEPS[@]}"; do command -v "$c" >/dev/null 2>&1 || MISSING+=("$c"); done
DEP_PID=""
if ((${#MISSING[@]} > 0)); then
  (
    # 子 shell 继承父的 EXIT trap；显式清除，避免后台退出误删父的 TMP
    trap - EXIT
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq || exit 1
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING[@]}" ca-certificates >/dev/null 2>&1 || exit 1
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q "${MISSING[@]}" ca-certificates >/dev/null 2>&1 || exit 1
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q "${MISSING[@]}" ca-certificates >/dev/null 2>&1 || exit 1
    else
      exit 1
    fi
  ) &
  DEP_PID=$!
fi

if (( HAVE_CURL )); then
  curl -fsSL --retry 3 --retry-delay 1 --max-time 180 -o "$TMP/src.tar.gz" "$ARCHIVE_URL" \
    || die "下载源码包失败：$ARCHIVE_URL"
else
  wget -q --tries=3 -O "$TMP/src.tar.gz" "$ARCHIVE_URL" || die "下载源码包失败：$ARCHIVE_URL"
fi

if [[ -n $DEP_PID ]]; then
  if ! wait "$DEP_PID"; then
    for c in "${MISSING[@]}"; do command -v "$c" >/dev/null 2>&1 || die "依赖安装失败：$c"; done
  fi
fi

# 2. 解压并校验（防止下载被劫持或源码包损坏）
command -v tar >/dev/null 2>&1 || die "缺少 tar"
tar -xzf "$TMP/src.tar.gz" -C "$TMP" --strip-components=1 || die "源码包解压失败"

[[ -f "$TMP/sb" && -f "$TMP/install.sh" && -f "$TMP/lib/common.sh" ]] \
  || die "源码包不完整"

# 修复（审查 BUG-07）：原只校验 sb 与 install.sh，lib/*.sh、web/*.py、systemd/*
# 可被同包替换而校验全过。改为内嵌全量清单（安装器自身是信任根），逐个校验
# 所有会被 root 执行/加载的运行时文件。
cat > "$TMP/.expected-sha256" <<'SUMS'
3ececeba6848d4d7c8b68d8862638c49034b51f6246e7b80643ba91e59177a06  sb
05317b2e3104b44c2f9f9312c6dde5b77dfbcbdae8c717dc4d66bbd074b3d392  install.sh
e8a7eeefeb49de89beeb57657b7257bebd942fcf15d4cbf02421150c1557d9f6  lib/common.sh
27e83515c70d394840e745926864b27388faf5603fe6ee58aba50ce9af5ce2c0  lib/config.sh
1ba4db43dc2226711a8857766e57107218b2f37d090756e539213033bcdd31ef  lib/protocols.sh
d162dc7f45bc3f9b04ab9f1c6e7b71c07e1e5416e90bbce8a8e2c78e3b1b167d  web/server.py
5374b701dbc128b26776ebdaab0558d61cca58d7499207776d7495838796ae53  web/setup.py
c91029a3ca4e3cc110c4fe813e83c24560c1a394bf4e1f485bc24605937d554f  web/public.py
df2cf0d50edf2b57723dac0e0fd32e21a27911072fd661195c7e2b5a411af200  web/panelinfo.py
a2d6d31a3e14517089b915cd2cfb639b1ced4d221d50521dc624c7995888a7c4  web/qrcode.py
904d8882af6f043cc9e8b419dd697e97a3c5166b873b3dff5f68fab0f2888889  web/index.html
de221df993fbb43dab914312b26b0e09958479372c053aa997ec9ae71465d090  systemd/sing-box.service
ca694fcee41924caa2bafbb71d8070f56afe91897addc89da64c4cf9390c4dac  systemd/sb-web.service
SUMS
( cd "$TMP" && sha256sum -c .expected-sha256 ) || die "源码完整性校验失败（存在被篡改的文件，已拒绝安装）"
# 单一真相源：期望哈希从刚校验过的清单读取，避免与独立变量不同步。
EXPECT_SB_SHA256=$(awk '$2=="sb"{print $1; exit}' "$TMP/.expected-sha256")
EXPECT_INSTALL_SHA256=$(awk '$2=="install.sh"{print $1; exit}' "$TMP/.expected-sha256")
rm -f "$TMP/.expected-sha256"
SB_SHA=$(sha256sum "$TMP/sb" | awk '{print $1}')
[[ "$SB_SHA" == "$EXPECT_SB_SHA256" ]] || die "sb 校验失败（可能下载被篡改）"

INSTALL_SHA=$(sha256sum "$TMP/install.sh" | awk '{print $1}')
[[ "$INSTALL_SHA" == "$EXPECT_INSTALL_SHA256" ]] || die "install.sh 校验失败"

# 3. 调用真正的安装器，参数原样透传（如 -v v1.14.8 / --update）
chmod 0755 "$TMP/install.sh" 2>/dev/null || true
bash "$TMP/install.sh" "$@"
