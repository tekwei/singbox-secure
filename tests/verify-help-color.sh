#!/usr/bin/env bash
# 验证帮助菜单双色：标题亮绿(92)、正文浅绿(32)；管道捕获为纯文本
set -u
echo "=== pipe capture (no TTY) ==="
27 > /tmp/help_pipe.txt 2>&1
if LC_ALL=C grep -q $'\033' /tmp/help_pipe.txt; then
  echo "FAIL: unexpected ESC in piped output"
else
  echo "PASS: piped output is plain text"
fi
if LC_ALL=C grep -q '「3」' /tmp/help_pipe.txt; then
  echo "PASS: no backtick command-substitution risk"
else
  echo "INFO: bracket text not found"
fi

echo "=== TTY via script(1) ==="
if command -v script >/dev/null 2>&1; then
  script -qec "27" /dev/null > /tmp/help_tty.txt 2>&1
  B=$(LC_ALL=C grep -c $'\033\[92m' /tmp/help_tty.txt || true)
  L=$(LC_ALL=C grep -c $'\033\[32m' /tmp/help_tty.txt || true)
  echo "bright-green(92) lines=$B ; light-green(32) lines=$L"
  if [ "$B" -gt 0 ] && [ "$L" -gt 0 ]; then
    echo "PASS: two-tone color present"
  else
    echo "FAIL: two-tone color missing"
    head -c 200 /tmp/help_tty.txt | cat -v
  fi
else
  echo "INFO: script(1) unavailable, skipping TTY check"
fi

echo "=== syntax ==="
bash -n /usr/local/bin/sb && echo "PASS: syntax OK"
