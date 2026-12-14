#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""sb web info - 显示 Web 面板的访问模式、监听地址与访问地址。

安全说明：
  - 本脚本由 sb CLI 以 root 调用，直接读取 web.json。
  - 面板密码只以 PBKDF2 哈希存储，不落明文、无法查看；忘记密码请用
    onekey.sh --reset-web-password 重置（新密码仅在重置那一刻显示一次）。
"""
import argparse
import ipaddress
import json
import os
import socket
import sys

DEFAULT_CONFIG = "/etc/sing-box/web.json"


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


def main():
    ap = argparse.ArgumentParser(description="查看 Web 面板访问信息")
    ap.add_argument("-c", "--config", default=DEFAULT_CONFIG)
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
    print("  面板密码：不保存明文、无法查看；忘记请用 --reset-web-password 重置（新密码仅显示一次）")


if __name__ == "__main__":
    main()
