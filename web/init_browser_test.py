#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""仅用于本地 WSL 浏览器测试：非交互生成 /etc/sing-box/web.json。"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from setup import hash_password  # noqa: E402

# 修复（审查 BUG-11）：原先内置固定默认密码 BrowserTest2026，任何人拷到服务器
# 执行一次就把 root 面板密码改成公开常量，等于一键交出控制权。改为强制环境变量，
# 缺失即退出，绝不提供可用默认密码。
password = os.environ.get("SBWEB_TEST_PASSWORD", "")
if len(password) < 8:
    sys.exit("ERROR: 必须设置 SBWEB_TEST_PASSWORD 环境变量（至少 8 位），本脚本不提供默认密码")
config_path = "/etc/sing-box/web.json"
cfg = {
    "host": "127.0.0.1",
    "port": 8090,
    "sb_bin": "/usr/local/bin/sb",
    "session_ttl": 3600,
    "max_failed": 5,
    "audit_log": "/var/log/sb-web-audit.log",
    "password_hash": hash_password(password),
}
with open(config_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(config_path, 0o600)
print("written:", config_path)
print("password length:", len(password))
