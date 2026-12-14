#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""sb-web 公网模式配置工具。

职责：
  1. 生成自签 TLS 证书（SAN 含访问 IP / 域名），消除"证书与地址不匹配"告警。
  2. 在 web.json 中开启/关闭公网模式，管理 allow_cidrs 来源白名单。

安全约束（与 server.py 的 fail-closed 对齐）：
  - 私钥 0600 root:root，证书目录 0700。
  - 关闭公网模式时保留证书文件，但把 host 收回 127.0.0.1，且不再校验证书。
  - 任何配置写入均为临时文件 + 原子替换，避免半写入导致服务启动失败。
"""
import argparse
import ipaddress
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile

DEFAULT_CONFIG = "/etc/sing-box/web.json"
DEFAULT_CERT_DIR = "/etc/sing-box/certs"
CERT_NAME = "web.crt"
KEY_NAME = "web.key"


def load_cfg(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def save_cfg(path, cfg):
    """原子写入并锁定为 0600。"""
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".webjson.", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(cfg, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def detect_public_ip():
    """自动识别公网 IP：复用 panelinfo 实现，失败时退回 UDP 路由法。"""
    try:
        from panelinfo import detect_public_ip as _detect
        return _detect()
    except Exception:
        pass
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


def detect_private_ips():
    """探测本机私网 IP，写进证书 SAN 以便同内网直接用内网地址访问。"""
    try:
        from panelinfo import detect_private_ips as _detect
        return _detect()
    except Exception:
        return []


def normalize_cidrs(values):
    """校验并规范化 CIDR 列表；返回 (规范列表, 非法项列表)。"""
    good, bad = [], []
    for v in values or []:
        v = v.strip()
        if not v:
            continue
        try:
            net = ipaddress.ip_network(v, strict=False)
            good.append(str(net))
        except ValueError:
            bad.append(v)
    # 去重且保序
    seen, uniq = set(), []
    for v in good:
        if v not in seen:
            seen.add(v)
            uniq.append(v)
    return uniq, bad


def gen_cert(cert_dir, ips, domains, days=3650):
    """用 openssl 生成自签证书，SAN 含所有 IP 与域名。

    返回 (cert_path, key_path, san_string)。
    """
    if not shutil.which("openssl"):
        sys.exit("ERROR: 需要 openssl 生成证书（apt install openssl）")
    san_items = []
    for ip in ips:
        try:
            ipaddress.ip_address(ip)
            san_items.append("IP:" + ip)
        except ValueError:
            sys.exit("ERROR: --ip 不是合法 IP：%s" % ip)
    for d in domains:
        san_items.append("DNS:" + d)
    if not san_items:
        sys.exit("ERROR: 至少需要 --ip 或 --domain 之一用于证书 SAN")
    san = ",".join(san_items)

    os.makedirs(cert_dir, mode=0o700, exist_ok=True)
    os.chmod(cert_dir, 0o700)
    cert = os.path.join(cert_dir, CERT_NAME)
    key = os.path.join(cert_dir, KEY_NAME)

    cnf_fd, cnf = tempfile.mkstemp(prefix="sbcert.", suffix=".cnf")
    try:
        with os.fdopen(cnf_fd, "w", encoding="utf-8") as f:
            f.write(
                "[req]\n"
                "distinguished_name=dn\n"
                "x509_extensions=v3\n"
                "prompt=no\n"
                "[dn]\n"
                "CN=sb-web\n"
                "[v3]\n"
                "subjectAltName=%s\n"
                "basicConstraints=critical,CA:FALSE\n"
                "extendedKeyUsage=serverAuth\n"
                "keyUsage=critical,digitalSignature,keyEncipherment\n" % san
            )
        cmd = ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
               "-keyout", key, "-out", cert, "-days", str(days), "-config", cnf]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            sys.exit("ERROR: 证书生成失败：%s" % (r.stderr or r.stdout).strip()[-500:])
    finally:
        if os.path.exists(cnf):
            os.unlink(cnf)

    os.chmod(key, 0o600)
    os.chmod(cert, 0o644)
    return cert, key, san


def cmd_enable(a):
    cfg = load_cfg(a.config)
    allow, bad = normalize_cidrs(a.allow)
    if bad:
        sys.exit("ERROR: 非法 CIDR：%s" % ", ".join(bad))
    # 两种来源策略二选一：--any 开放任意来源，否则必须给出白名单。
    # 两者不可同时指定，避免用户误以为"开放模式"仍有白名单保护。
    if a.any and allow:
        sys.exit("ERROR: --any（任意来源）与 --allow（白名单）不可同时使用")
    if not a.any and not allow:
        sys.exit("ERROR: 请指定至少一条 --allow CIDR（如 1.2.3.4/32），或用 --any 开放任意来源")

    ips = list(a.ip or [])
    detected = ""
    if not ips:
        detected = detect_public_ip()
        if detected:
            ips = [detected]

    # 把本机私网 IP 一起写进 SAN：同 VPC/局域网内用内网地址访问时，
    # 浏览器不会再额外报“地址与证书不匹配”（自签告警仍属正常）。
    lan_ips = detect_private_ips()
    for lan_ip in lan_ips:
        if lan_ip not in ips:
            ips.append(lan_ip)

    domains = list(a.domain or [])
    # 开放模式下访问来源不固定，证书 SAN 无法覆盖所有 IP；
    # 至少放入 127.0.0.1/localhost 保证 SAN 非空且本机自检可校验。
    if a.any and not ips and not domains:
        ips = ["127.0.0.1"]
        domains = ["localhost"]
    cert, key, san = gen_cert(a.cert_dir, ips, domains, a.days)

    cfg["host"] = "0.0.0.0"
    cfg["port"] = a.port if a.port else int(cfg.get("port", 8090))
    cfg["tls_cert"] = cert
    cfg["tls_key"] = key
    # 记录公网/私网 IP，供 sb web info 直接显示。
    # 注意：开放模式下没有可用 IP 时会用 127.0.0.1 填 SAN，不能把它当成公网 IP 存下来。
    for candidate in ips:
        try:
            addr = ipaddress.ip_address(str(candidate).strip())
        except ValueError:
            continue
        if addr.version == 4 and addr.is_global:
            cfg["public_ip"] = str(candidate).strip()
            break
    if lan_ips:
        cfg["private_ips"] = list(lan_ips)
    if a.any:
        cfg["open_access"] = True
        cfg.pop("allow_cidrs", None)
    else:
        cfg["open_access"] = False
        cfg["allow_cidrs"] = allow
    save_cfg(a.config, cfg)

    ip_hint = cfg.get("public_ip") or (ips[0] if ips else "<你的VPS公网IP>")
    scheme_host = (domains[0] if domains else ip_hint)
    print("已开启公网模式" + ("（任意来源）" if a.any else "（IP 白名单）"))
    print("  监听：0.0.0.0:%d（仅 HTTPS）" % cfg["port"])
    print("  证书 SAN：%s" % san)
    if lan_ips:
        print("  局域网 IP（已写入 SAN）：%s" % ", ".join(lan_ips))
    if a.any:
        print("  来源：任意 IP（已放开白名单；请务必用云安全组限制面板端口可达 IP）")
    else:
        print("  白名单：%d 条（%s）" % (len(allow), ", ".join(allow)))
    print("  访问：https://%s:%d" % (scheme_host, cfg["port"]))
    print("  证书为自签，浏览器会提示不安全，请核对指纹后继续；客户端需跳过证书校验。")
    print("下一步：systemctl restart sb-web，并确认云安全组/VPS 防火墙放行 %d/tcp" % cfg["port"])


def cmd_disable(a):
    cfg = load_cfg(a.config)
    cfg["host"] = "127.0.0.1"
    cfg.pop("tls_cert", None)
    cfg.pop("tls_key", None)
    cfg.pop("allow_cidrs", None)
    cfg.pop("open_access", None)
    save_cfg(a.config, cfg)
    print("已关闭公网模式，面板收回 127.0.0.1（证书文件保留未删除）。")
    print("下一步：systemctl restart sb-web")


def cmd_allow(a):
    cfg = load_cfg(a.config)
    current, _ = normalize_cidrs(cfg.get("allow_cidrs"))
    if a.action == "list":
        if current:
            print("\n".join(current))
        else:
            print("(空)")
        return
    wanted, bad = normalize_cidrs(a.cidrs)
    if bad:
        sys.exit("ERROR: 非法 CIDR：%s" % ", ".join(bad))
    if not wanted:
        sys.exit("ERROR: 请提供 CIDR")
    if a.action == "add":
        for v in wanted:
            if v not in current:
                current.append(v)
    elif a.action == "remove":
        current = [v for v in current if v not in wanted]
    cfg["allow_cidrs"] = current
    save_cfg(a.config, cfg)
    print("白名单已更新，当前 %d 条：" % len(current))
    print("\n".join(current) if current else "(空)")
    print("下一步：systemctl restart sb-web 使白名单生效")


def main():
    ap = argparse.ArgumentParser(description="sb-web 公网模式配置工具")
    ap.add_argument("-c", "--config", default=DEFAULT_CONFIG)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("enable", help="开启公网模式并签发证书")
    p.add_argument("--allow", action="append", default=[], metavar="CIDR",
                   help="来源 IP 白名单，可多次；如 1.2.3.4/32（与 --any 二选一）")
    p.add_argument("--any", action="store_true",
                   help="开放任意来源访问（不再限制 IP；请另用云安全组限制面板端口）")
    p.add_argument("--ip", action="append", default=[], metavar="IP",
                   help="写入证书 SAN 的 IP，可多次；缺省自动探测公网 IP，并自动并入本机内网 IP")
    p.add_argument("--domain", action="append", default=[], metavar="DOMAIN",
                   help="写入证书 SAN 的域名，可多次")
    p.add_argument("--port", type=int, default=0)
    p.add_argument("--cert-dir", default=DEFAULT_CERT_DIR)
    p.add_argument("--days", type=int, default=3650)
    p.set_defaults(func=cmd_enable)

    p = sub.add_parser("disable", help="关闭公网模式，收回本机")
    p.set_defaults(func=cmd_disable)

    p = sub.add_parser("allow", help="管理来源白名单")
    p.add_argument("action", choices=("add", "remove", "list"))
    p.add_argument("cidrs", nargs="*")
    p.set_defaults(func=cmd_allow)

    a = ap.parse_args()
    if not os.path.isfile(a.config):
        sys.exit("ERROR: 配置文件不存在：%s（先运行 sb web setup）" % a.config)
    a.func(a)


if __name__ == "__main__":
    main()
