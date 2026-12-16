#!/usr/bin/env bash
# verify-installer-hashes.sh - 安装器内嵌哈希必须自洽
# 防止只更新了 SUMS 清单却漏改独立 EXPECT_* 变量（曾导致 VPS 安装报
# "sb 校验失败"，实际是安装器自相矛盾，而非下载被篡改）。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PASS=0 FAIL=0
ok(){ PASS=$((PASS+1)); printf 'PASS %s\n' "$*"; }
no(){ FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }

# 只提取 <<'SUMS' ... SUMS 之间的清单内容
sums_block(){ awk '/<<.?SUMS.?/{f=1;next} /^SUMS$/{f=0} f' "$1"; }

for inst in onekey.sh bootstrap.sh; do
  f="$ROOT/$inst"
  [[ -f $f ]] || { no "$inst 不存在"; continue; }

  exp_sb=$(grep -m1 '^EXPECT_SB_SHA256=' "$f" | sed 's/.*="\([0-9a-f]*\)".*/\1/')
  exp_ins=$(grep -m1 '^EXPECT_INSTALL_SHA256=' "$f" | sed 's/.*="\([0-9a-f]*\)".*/\1/')

  block=$(sums_block "$f")
  sum_sb=$(printf '%s\n' "$block" | awk '$2=="sb"{print $1; exit}')
  sum_ins=$(printf '%s\n' "$block" | awk '$2=="install.sh"{print $1; exit}')

  [[ -n $exp_sb && $exp_sb == "$sum_sb" ]] \
    && ok "$inst: EXPECT_SB_SHA256 == SUMS.sb ($exp_sb)" \
    || no "$inst: sb 哈希不一致 variable=$exp_sb sums=$sum_sb"

  [[ -n $exp_ins && $exp_ins == "$sum_ins" ]] \
    && ok "$inst: EXPECT_INSTALL_SHA256 == SUMS.install.sh ($exp_ins)" \
    || no "$inst: install.sh 哈希不一致 variable=$exp_ins sums=$sum_ins"

  bad=$(printf '%s\n' "$block" | awk 'NF==2 && (length($1)!=64 || $1 !~ /^[0-9a-f]+$/){print}')
  [[ -z $bad ]] && ok "$inst: SUMS 清单哈希格式合法" || no "$inst: SUMS 含非法哈希行: $bad"

  n=$(printf '%s\n' "$block" | awk 'NF==2{c++} END{print c+0}')
  [[ $n -ge 13 ]] && ok "$inst: SUMS 清单覆盖 $n 个运行时文件" || no "$inst: SUMS 清单仅 $n 项"
done

echo "=== 结果 PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
