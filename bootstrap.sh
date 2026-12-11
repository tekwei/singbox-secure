#!/usr/bin/env bash
# bootstrap.sh - 一行命令安装入口
# 用法：bash <(wget -qO- https://raw.githubusercontent.com/tekwei/singbox-secure/main/bootstrap.sh)
# 作用：下载固定提交的源码包，校验核心脚本 SHA256，然后调用真正的 install.sh
set -euo pipefail

ARCHIVE_URL="https://github.com/tekwei/singbox-secure/archive/b90fa7f.tar.gz"
EXPECT_SB_SHA256="490d16698afac91626961e23b081091b4cfeeb216f1aba7ea424cbb1ee172a3e"
EXPECT_INSTALL_SHA256="f2443334d88c22aff9c9b7f1975f986ba8da64ba042eda2334b0b85fb9af1966"

TMP=""
cleanup() { [[ -n "$TMP" ]] && rm -rf "$TMP"; }
trap cleanup EXIT

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# 1. 下载源码包（优先 curl，回退 wget）
command -v curl >/dev/null 2>&1 && HAVE_CURL=1 || HAVE_CURL=0
command -v wget >/dev/null 2>&1 && HAVE_WGET=1 || HAVE_WGET=0
(( HAVE_CURL || HAVE_WGET )) || die "需要 curl 或 wget 其中之一"

TMP=$(mktemp -d) || die "无法创建临时目录"
if (( HAVE_CURL )); then
  curl -fsSL --retry 2 --max-time 120 -o "$TMP/src.tar.gz" "$ARCHIVE_URL" \
    || die "下载源码包失败：$ARCHIVE_URL"
else
  wget -qO "$TMP/src.tar.gz" "$ARCHIVE_URL" || die "下载源码包失败：$ARCHIVE_URL"
fi

# 2. 解压并校验（防止下载被劫持或源码包损坏）
command -v tar >/dev/null 2>&1 || die "缺少 tar"
tar -xzf "$TMP/src.tar.gz" -C "$TMP" --strip-components=1 || die "源码包解压失败"

[[ -f "$TMP/sb" && -f "$TMP/install.sh" && -f "$TMP/lib/common.sh" ]] \
  || die "源码包不完整"

SB_SHA=$(sha256sum "$TMP/sb" | awk '{print $1}')
[[ "$SB_SHA" == "$EXPECT_SB_SHA256" ]] || die "sb 校验失败（可能下载被篡改）"

INSTALL_SHA=$(sha256sum "$TMP/install.sh" | awk '{print $1}')
[[ "$INSTALL_SHA" == "$EXPECT_INSTALL_SHA256" ]] || die "install.sh 校验失败"

# 3. 调用真正的安装器，参数原样透传（如 -v v1.14.8 / --update）
chmod 0755 "$TMP/install.sh" 2>/dev/null || true
bash "$TMP/install.sh" "$@"
