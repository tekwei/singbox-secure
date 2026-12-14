#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""sb web info - 显示 Web 面板的访问地址、端口与密码（仅本机 root 可读）。

安全说明：
  - 本脚本由 sb CLI 以 root 调用，直接读取 web.json 与 web.pass，
    密码不经过 HTTP 接口、不写审计日志、不出现在进程参数中。
  - web.pass 为 0600 root:root 的明文密码文件，仅为满足"查看密码"需求；
    如该文件不存在（旧版本安装或手工 setup），会明确提示如何重建。
"""
import argparse
import ipaddress
import json
import os
import socket
import sys

DEFAULT_CONFIG = "/etc/sing-box/web.json"
PASS_FILE = "/etc/sing-box/web.pass"


def detect_public_ip():
    """尽力探测公网 IP（UDP 路由法，不实际发包）；失败返回空串。"""
    for target in ("8.8.8.8", "1.1.1.1"):
        s = None
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.settimeout(1)
            s.connect((target, 53))
            ip = s.getsockname()[0]
            if ip and not ipaddress.ip_address(ip).is_private:
                return ip
        except (OSError, ValueError):
            pass
        finally:
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass
    return ""


def read_password(path, cfg):
    """优先读明文文件；不存在则尝试从密码哈希提示无法还原。"""
    try:
        with open(path, encoding="utf-8") as f:
            pw = f.read().strip()
        if pw:
            return pw, None
    except OSError:
        pass
    return "", "未找到明文密码文件 %s（旧版本不会保存明文，无法从哈希反推）" % path


def main():
    ap = argparse.ArgumentParser(description="查看 Web 面板访问信息")
    ap.add_argument("-c", "--config", default=DEFAULT_CONFIG)
    ap.add_argument("--pass-file", default=PASS_FILE)
    a = ap.parse_args()

    if not os.path.isfile(a.config):
        sys.exit("ERROR: 面板未初始化：%s（先运行 sb web setup 或全量一键安装）" % a.config)
    with open(a.config, encoding="utf-8") as f:
        cfg = json.load(f)

    host = cfg.get("host", "127.0.0.1")
    port = int(cfg.get("port", 8090))
    public = host not in ("127.0.0.1", "localhost", "::1")
    tls = public and cfg.get("tls_cert") and cfg.get("tls_key")
    scheme = "https" if tls else "http"
    mode = cfg.get("open_access", False)
    allow = cfg.get("allow_cidrs") or []

    if mode:
        access = "任意 IP（公网开放）"
    elif allow:
        access = "IP 白名单 %d 条" % len(allow)
    else:
        access = "仅本机（SSH 隧道）"

    ip = detect_public_ip() if public else ""
    display_host = ip or "<VPS公网IP>"

    pw, pw_err = read_password(a.pass_file, cfg)

    print("=== Web 面板信息 ===")
    print("  访问模式：%s" % access)
    print("  监听地址：%s:%d" % (host, port))
    if public:
        print("  访问地址：%s://%s:%d" % (scheme, display_host, port))
        if mode:
            print("  防火墙：请在云安全组限制 %d/tcp 的来源 IP（面板对全网开放，密码是唯一防线）" % port)
        print("  证书：自签，浏览器会提示不安全；客户端需跳过证书校验")
    else:
        print("  访问地址：%s://127.0.0.1:%d" % (scheme, port))
        print("  SSH 隧道：ssh -L %d:127.0.0.1:%d root@你的VPS" % (port, port))
    if pw:
        print("  面板密码：%s" % pw)
    else:
        print("  面板密码：%s" % pw_err)
        print("            重置：bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --reset-web-password")


if __name__ == "__main__":
    main()
