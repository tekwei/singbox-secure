#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""sb-web 初始化：生成密码哈希与配置文件（600 权限）。"""
import argparse
import getpass
import hashlib
import json
import os
import secrets
import sys

def hash_password(pw, salt=None, iters=200000):
    salt = salt or secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), bytes.fromhex(salt), iters)
    return "pbkdf2$%d$%s$%s" % (iters, salt, dk.hex())

def main():
    ap = argparse.ArgumentParser(description="sb-web 初始化")
    ap.add_argument("-c", "--config", default="/etc/sing-box/web.json")
    ap.add_argument("-p", "--port", type=int, default=8090)
    a = ap.parse_args()

    if os.path.exists(a.config):
        ans = input("配置已存在：%s，覆盖？[y/N] " % a.config).strip().lower()
        if ans not in ("y", "yes"):
            sys.exit("已取消")

    pw = getpass.getpass("设置面板密码（至少 12 位）: ")
    if len(pw) < 12:
        sys.exit("ERROR: 密码至少 12 位")
    if pw != getpass.getpass("再次输入密码: "):
        sys.exit("ERROR: 两次输入不一致")

    cfg = {
        "host": "127.0.0.1",
        "port": a.port,
        "sb_bin": "/usr/local/bin/sb",
        "session_ttl": 3600,
        "max_failed": 5,
        "audit_log": "/var/log/sb-web-audit.log",
        "password_hash": hash_password(pw),
    }
    d = os.path.dirname(os.path.abspath(a.config))
    os.makedirs(d, exist_ok=True)
    with open(a.config, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.chmod(a.config, 0o600)
    print("已写入：%s (0600)" % a.config)
    print("启动：python3 /etc/sing-box/web/server.py -c %s" % a.config)
    print("访问：http://127.0.0.1:%d （建议 SSH 隧道：-L %d:127.0.0.1:%d）" % (a.port, a.port, a.port))

if __name__ == "__main__":
    main()
