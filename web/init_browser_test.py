#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""仅用于本地 WSL 浏览器测试：非交互生成 /etc/sing-box/web.json。"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from setup import hash_password  # noqa: E402

password = os.environ.get("SBWEB_TEST_PASSWORD", "BrowserTest2026")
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
