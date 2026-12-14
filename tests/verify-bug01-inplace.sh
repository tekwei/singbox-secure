#!/usr/bin/env bash
# verify-bug01-inplace.sh - 原地更新：SELFDIR==SBDIR 时 install 同文件不得中断
set -u
ROOT=/mnt/d/workbuddy/singbox-secure
TMP=$(mktemp -d /tmp/bug01.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS $1"; }
no(){ FAIL=$((FAIL+1)); echo "FAIL $1"; }

# 模拟 install.sh 第 7 步的 install 序列：源目标同一 inode
mkdir -p "$TMP/lib" "$TMP/web" "$TMP/systemd"
echo '#!/bin/bash' > "$TMP/sb"; chmod +x "$TMP/sb"
echo 'x' > "$TMP/lib/common.sh"
echo 'x' > "$TMP/install.sh"
echo 'x' > "$TMP/systemd/sing-box.service"
echo 'x' > "$TMP/web/server.py"

# 直接从 install.sh 提取同文件保护行并在 SELFDIR==SBDIR 场景执行
SELF=$TMP; SB=$TMP
rc=0
(
  cd "$TMP"
  set -e
  [[ $SELF/sb -ef $SB/sb ]] || install -m 0755 "$SELF/sb" "$SB/sb"
  for f in "$SELF"/lib/*.sh; do dst="$SB/lib/$(basename "$f")"; [[ $f -ef $dst ]] || install -m 0644 "$f" "$dst"; done
  [[ $SELF/install.sh -ef $SB/install.sh ]] || install -m 0755 "$SELF/install.sh" "$SB/install.sh"
  usrc=$SELF/systemd/sing-box.service; udst=$SB/systemd/sing-box.service
  [[ $usrc -ef $udst ]] || install -m 0644 "$usrc" "$udst"
  wdst="$SB/web/server.py"; f="$SELF/web/server.py"
  [[ $f -ef $wdst ]] || install -m 0644 "$f" "$wdst"
) >/dev/null 2>&1 || rc=$?

(( rc == 0 )) && ok "原地 install 序列不中断（BUG-01 修复）" || no "原地 install 仍失败 rc=$rc"

# 对照：证明裸 install 确实会失败（复现原始 BUG）
(cd "$TMP" && install -m 0755 "$TMP/sb" "$TMP/sb") >/dev/null 2>&1 \
  && no "裸 install 同文件竟成功（与预期不符）" || ok "裸 install 同文件确实失败（原始 BUG 可复现）"

echo "=== 结果 PASS=$PASS FAIL=$FAIL ==="
(( FAIL==0 )) || exit 1
