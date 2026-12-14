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
import subprocess
import sys
import urllib.request

DEFAULT_CONFIG = "/etc/sing-box/web.json"
PUBLIC_IP_ENDPOINTS = (
    "https://api.ipify.org",
    "https://ifconfig.me/ip",
    "https://icanhazip.com",
    "https://ipinfo.io/ip",
)


def valid_public_ipv4(text):
    """只接受合法、可路由的公网 IPv4；其余一律视为无效。"""
    text = (text or "").strip()
    try:
        addr = ipaddress.ip_address(text)
    except ValueError:
        return ""
    if addr.version == 4 and addr.is_global and not addr.is_private:
        return text
    return ""


def valid_private_ipv4(text):
    """接受 RFC1918 私网 IPv4；排除 loopback/链路本地/组播/保留地址。"""
    text = (text or "").strip().split("/")[0]
    try:
        addr = ipaddress.ip_address(text)
    except ValueError:
        return ""
    if addr.version != 4 or not addr.is_private:
        return ""
    if (addr.is_loopback or addr.is_link_local or addr.is_multicast
            or addr.is_unspecified or addr.is_reserved):
        return ""
    return text


def detect_private_ips():
    """探测本机私网 IP（hostname -I + ip addr），去重后最多返回 8 个。"""
    found = []

    def add(token):
        ip = valid_private_ipv4(token)
        if ip and ip not in found:
            found.append(ip)

    try:
        out = subprocess.check_output(["hostname", "-I"], text=True, timeout=2)
        for token in out.split():
            add(token)
    except Exception:
        pass

    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "scope", "global"],
            text=True, timeout=2,
        )
        for token in out.replace("\n", " ").split():
            if "/" in token:
                add(token)
    except Exception:
        pass

    return found[:8]


def detect_public_ip():
    """自动识别 VPS 公网 IP。

    优先查询外部服务（可穿过 VPS 常见的 NAT/内网网卡），再退回 UDP 路由法
    与 hostname -I。失败返回空串，由调用方决定是否显示占位符。
    """
    for url in PUBLIC_IP_ENDPOINTS:
        try:
            with urllib.request.urlopen(url, timeout=3) as r:
                ip = valid_public_ipv4(r.read(64).decode("ascii", "ignore"))
            if ip:
                return ip
        except Exception:
            pass

    for target in ("8.8.8.8", "1.1.1.1"):
        s = None
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.settimeout(1)
            s.connect((target, 53))
            ip = valid_public_ipv4(s.getsockname()[0])
            if ip:
                return ip
        except (OSError, ValueError):
            pass
        finally:
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass

    try:
        out = subprocess.check_output(["hostname", "-I"], text=True, timeout=2)
        for token in out.split():
            ip = valid_public_ipv4(token)
            if ip:
                return ip
    except Exception:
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

    # 安装时已把自动识别的公网 IP 写入 web.json，优先使用，避免每次查询外网。
    ip = valid_public_ipv4(str(cfg.get("public_ip", "")))
    if public and not ip:
        ip = detect_public_ip()
    display_host = ip or "<VPS公网IP>"

    # 内网 IP：新安装会写入 web.json 并进入证书 SAN；旧安装则现场探测。
    private_ips = []
    for value in (cfg.get("private_ips") or []):
        lan_ip = valid_private_ipv4(str(value))
        if lan_ip and lan_ip not in private_ips:
            private_ips.append(lan_ip)
    if public and not private_ips:
        private_ips = detect_private_ips()

    print("=== Web 面板信息 ===")
    print("  访问模式：%s" % access)
    print("  监听地址：%s:%d" % (host, port))
    if public:
        print("  VPS 公网 IP：%s%s" % (
            display_host,
            "" if ip else "（未识别，请用 onekey.sh --web-ip 指定）",
        ))
        if private_ips:
            print("  局域网 IP：%s" % ", ".join(private_ips))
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
