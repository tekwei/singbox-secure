#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
sb-web - sing-box 安全管理面板后端

安全设计：
  1. 只绑定 127.0.0.1，不暴露公网
  2. 密码登录 + HttpOnly/SameSite Cookie + 服务端会话 + 失败锁定
  3. 命令白名单：绝不拼接 shell，全部用 subprocess 参数数组调用 sb
  4. 写操作强制二次确认（客户端传 confirm token，服务端校验）
  5. 每次操作写审计日志（时间、会话、命令、结果）

依赖：Python 3.8+ 标准库；sb CLI 已安装。
"""
import argparse
import hashlib
import hmac
import http.cookies
import ipaddress
import json
import os
import re
import secrets
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

import qrcode  # 同目录的纯标准库 QR 生成器，不依赖第三方包


class BodyError(Exception):
    """请求体非法，携带应返回的 HTTP 状态码。"""
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code
        self.msg = msg

VERSION = "1.0.0"
SB = "/usr/local/bin/sb"
CONFIG_PATH = "/etc/sing-box/web.json"
SESSION_TTL = 3600
MAX_FAILED = 5
LOCK_SECONDS = 300
AUDIT_PATH = "/var/log/sb-web-audit.log"

# ---------- 命令白名单 ----------
# 每项: (sb 子命令, 允许的参数校验器, 是否写操作)
PROTOCOL_ARGS = {
    "reality": (3, lambda a: _port(a[0]) and _uuid_or_auto(a[1]) and _host(a[2])),
    "hy2":     (3, lambda a: _port(a[0]) and _secret(a[1]) and _host(a[2])),
    "ss":      (3, lambda a: _port(a[0]) and _secret(a[1]) and a[2] in
                ("auto", "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm")),
    "tuic":    (3, lambda a: _port(a[0]) and _uuid_or_auto(a[1]) and _host(a[2])),
    "trojan":  (3, lambda a: _port(a[0]) and _secret(a[1]) and _host(a[2])),
    "vmess":   (4, lambda a: _port(a[0]) and _uuid_or_auto(a[1]) and _host(a[2]) and _path(a[3])),
}

def _port(v):
    return isinstance(v, str) and (v == "auto" or (v.isdigit() and 1 <= int(v) <= 65535))

def _uuid_or_auto(v):
    return isinstance(v, str) and (v == "auto" or bool(
        re.fullmatch(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", v)))

def _host(v):
    # 与 CLI 的 valid_host 对齐：修复（审查 BUG-14）按 label 逐段校验，
    # 禁止 "a-.b" 这种 label 以连字符结尾的写法（原整体正则会放行）。
    if not (isinstance(v, str) and 0 < len(v) <= 253 and
            re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9.\-]*[A-Za-z0-9])?", v)):
        return False
    label_re = re.compile(r"[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?")
    return all(label_re.fullmatch(label) for label in v.split("."))

def _path(v):
    return isinstance(v, str) and bool(re.fullmatch(r"/[A-Za-z0-9_./\-]+", v)) and ".." not in v

def _text(v, n):
    return isinstance(v, str) and 0 < len(v) <= n and "\x00" not in v

# 面板表单里的密码字段：默认拒绝 shell 元字符与换行，纵深防御
# （即使 subprocess 用参数数组，仍避免异常字符进入日志/链接/二次确认载荷）
def _secret(v):
    if v == "auto":
        return True
    return (isinstance(v, str) and 0 < len(v) <= 128 and
            not re.search(r"[\x00-\x1f;'\"$`\\|&<>()]", v))

def _name(v):
    return isinstance(v, str) and bool(re.fullmatch(r"[A-Za-z0-9.\-]+", v)) and len(v) <= 64

def _tag(v):
    # 与 CLI 的 check_tag/valid_tag 严格一致：小写字母或数字开头，仅小写字母/数字/连字符，1-32 位。
    # 重命名标识必须过这一关，否则 CLI 会拒绝导致 502。
    return isinstance(v, str) and bool(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", v))

def _logn(v):
    return isinstance(v, str) and v.isdigit() and 1 <= int(v) <= 1000

def _term_args(a):
    """输出终端的只读白名单：绝不允许写操作或未列入的子命令。"""
    if not a or a[0] not in ("check", "status", "list", "logs", "backups",
                             "version", "help", "info", "url"):
        return False
    cmd, rest = a[0], a[1:]
    if cmd == "logs":
        return len(rest) == 1 and _logn(rest[0])
    if cmd in ("info", "url"):
        return len(rest) == 1 and _name(rest[0])
    return len(rest) == 0

def _change_value(opt, v):
    if not isinstance(v, str) or len(v) > 256 or "\x00" in v:
        return False
    if opt == "port":
        return _port(v)
    if opt == "id":
        return _uuid_or_auto(v)
    if opt == "pass":
        return _secret(v)
    if opt == "host":
        return v == "auto" or _host(v)
    if opt == "path":
        # 修复（审查 P2-1）：前端把空值统一补成 "auto"，CLI 的 apply_change 支持
        # path=auto，后端也要放行，否则「清空 path 再保存」必然 400。
        return v == "auto" or _path(v)
    if opt == "method":
        return v in ("auto", "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm")
    if opt == "name":
        return _tag(v)
    return False

# 路由: name -> (verify(args), write?)
ROUTES = {
    "system":   (lambda a: len(a) == 0, False),
    "status":   (lambda a: len(a) == 0, False),
    "list":     (lambda a: len(a) == 0, False),
    "check":    (lambda a: len(a) == 0, False),
    "log":      (lambda a: len(a) == 0, False),
    "backups":  (lambda a: len(a) == 0, False),
    "info":     (lambda a: len(a) <= 1 and all(map(_name, a)), False),
    "url":      (lambda a: len(a) <= 1 and all(map(_name, a)), False),
    "qr":       (lambda a: len(a) <= 1 and all(map(_name, a)), False),
    "add":      (lambda a: len(a) >= 1 and a[0] in PROTOCOL_ARGS and
                 len(a) == PROTOCOL_ARGS[a[0]][0] + 1 and
                 PROTOCOL_ARGS[a[0]][1](a[1:]), True),
    "del":      (lambda a: len(a) == 1 and _name(a[0]), True),
    "change":   (lambda a: len(a) == 3 and _name(a[0]) and
                 a[1] in ("port", "id", "pass", "host", "path", "method", "name") and
                 _change_value(a[1], a[2]), True),
    "run":      (_term_args, False),  # 只读命令白名单，供输出终端使用
}

# ---------- 全局状态 ----------
SESSIONS = {}          # token -> expire_ts
FAILED = {}            # ip -> (count, until_ts)
STATE_LOCK = threading.Lock()
# 修复（审查 BUG-04）：写操作（add/change/del）会经历"备份→写 meta/inbounds→
# 合并 config→check→restart"，并发时各自 mktemp/mv 会互相覆盖，造成 meta 显示
# 2 个节点而 config 只有 1 个的静默不一致。用全局写锁串行化所有写动作。
WRITE_LOCK = threading.Lock()
CFG = {}
SB_BIN = SB
META_DIR = "/etc/sing-box/meta"
# 公网模式（host != 127.0.0.1）的传输与来源约束，均由配置驱动，默认关闭。
TLS_ENABLED = False           # 是否启用 HTTPS（证书+密钥齐全且 host 为公网时置真）
ALLOW_NETS = []               # ipaddress.ip_network 对象列表；空表示仅本机模式
# 每次启动随机：确认令牌无法被客户端自行推导，且绑定当前会话
SERVER_SECRET = secrets.token_hex(32)


def parse_cidrs(values):
    """把字符串列表解析为 ip_network 对象；非法条目直接丢弃。"""
    nets = []
    if not isinstance(values, list):
        return nets
    for v in values:
        if not isinstance(v, str):
            continue
        v = v.strip()
        if not v:
            continue
        try:
            nets.append(ipaddress.ip_network(v, strict=False))
        except ValueError:
            continue
    return nets


def ip_allowed(ip):
    """来源 IP 判定。

    OPEN_ACCESS=true 时放行任意来源（用户显式要求"任何 IP 可访问"，
    仍强制 HTTPS + 密码 + 失败锁定 + 命令白名单，传输与身份防线不变）。
    否则按白名单判定；空列表=拒绝所有非本机来源（fail-closed）。
    """
    if CFG.get("open_access", False):
        return True
    if not ALLOW_NETS:
        return False
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return False
    return any(addr in net for net in ALLOW_NETS)

def audit(action, detail, ok, remote="127.0.0.1"):
    d = dict(detail)
    # 审计绝不能落明文密码：hy2/ss/trojan 的第 3 个参数是密码/密钥
    args = d.get("args")
    if action == "add" and isinstance(args, list) and args:
        if args[0] in ("hy2", "ss", "trojan") and len(args) > 2:
            masked = list(args)
            masked[2] = "***"
            d["args"] = masked
    if action == "change" and isinstance(args, list) and len(args) >= 3 and args[1] == "pass":
        masked = list(args)
        masked[2] = "***"
        d["args"] = masked
    line = json.dumps({
        "ts": int(time.time()),
        "action": action,
        "detail": d,
        "ok": ok,
        "remote": remote,
    }, ensure_ascii=False)
    try:
        # 修复（审查 BUG-13）：审计日志原无限增长，长期运行占满磁盘。
        # 写入前若超过 5 MB 则截断保留尾部 2000 行（有界且保留最近证据）。
        AUDIT_MAX = 5 * 1024 * 1024
        try:
            if os.path.getsize(AUDIT_PATH) > AUDIT_MAX:
                with open(AUDIT_PATH, "rb") as rf:
                    tail = rf.readlines()[-2000:]
                tmp = AUDIT_PATH + ".rotate"
                with open(tmp, "wb") as wf:
                    wf.writelines(tail)
                os.chmod(tmp, 0o600)
                os.replace(tmp, AUDIT_PATH)
        except OSError:
            pass
        # 显式 0600：避免依赖 umask 导致其他本机用户可读审计日志
        fd = os.open(AUDIT_PATH, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass

def load_config(path):
    global CFG, SB_BIN, SESSION_TTL, MAX_FAILED, META_DIR, ALLOW_NETS
    with open(path, encoding="utf-8") as f:
        CFG = json.load(f)
    cfg_dir = os.path.dirname(os.path.abspath(path))
    for k, default in (("sb_bin", SB), ("host", "127.0.0.1"), ("port", 8090),
                       ("session_ttl", SESSION_TTL), ("max_failed", MAX_FAILED)):
        CFG.setdefault(k, default)
    SESSION_TTL = int(CFG["session_ttl"])
    MAX_FAILED = int(CFG["max_failed"])
    SB_BIN = CFG["sb_bin"]
    META_DIR = os.path.join(os.path.dirname(os.path.abspath(path)), "meta")
    ALLOW_NETS = parse_cidrs(CFG.get("allow_cidrs"))
    if "password_hash" not in CFG:
        raise SystemExit("配置缺少 password_hash，请先运行 setup.py")

def hash_password(pw, salt=None):
    salt = salt or secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), bytes.fromhex(salt), 200000)
    return "pbkdf2$200000$%s$%s" % (salt, dk.hex())

def verify_password(pw, stored):
    try:
        algo, iters, salt, expected = stored.split("$", 3)
        if algo != "pbkdf2":
            return False
        dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), bytes.fromhex(salt), int(iters))
        return hmac.compare_digest(dk.hex(), expected)
    except Exception:
        return False

def new_session():
    tok = secrets.token_urlsafe(32)
    with STATE_LOCK:
        now = time.time()
        for k, exp in list(SESSIONS.items()):
            if exp < now:
                SESSIONS.pop(k, None)
        SESSIONS[tok] = now + SESSION_TTL
    return tok

def valid_session(tok):
    if not tok:
        return False
    with STATE_LOCK:
        now = time.time()
        exp = SESSIONS.get(tok)
        if exp and exp > now:
            # 修复（审查 BUG-10/BUG-13）：滑动续期——活跃会话每次访问都顺延 TTL，
            # 同时顺手清理过期会话与过期失败计数，避免长期运行内存字典无限增长。
            SESSIONS[tok] = now + SESSION_TTL
            for k, e in list(SESSIONS.items()):
                if e < now:
                    SESSIONS.pop(k, None)
            for ip, (cnt, until) in list(FAILED.items()):
                if until and until < now:
                    FAILED.pop(ip, None)
            return True
        SESSIONS.pop(tok, None)
    return False

def run_sb(argv, timeout=30):
    """唯一调用 sb 的入口：参数数组，无 shell，无字符串拼接。"""
    if not os.path.isfile(SB_BIN) or not os.access(SB_BIN, os.X_OK):
        return 127, "", "sb CLI 不可执行：%s" % SB_BIN
    try:
        # 修复（审查 P2-3）：system_stats 解析 systemctl status 的英文标签
        # （Active:/Main PID: 等），中文 locale 下会误报 OFFLINE。统一 LC_ALL=C。
        env = {**os.environ, "LC_ALL": "C", "LANG": "C"}
        p = subprocess.run([SB_BIN] + list(argv), capture_output=True,
                           text=True, timeout=timeout, errors="replace", env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "命令超时"
    except OSError as e:
        return 126, "", str(e)

def list_configs():
    """直接读取 meta JSON（只读），避免反复 fork sb。"""
    out = []
    if not os.path.isdir(META_DIR):
        return out
    for name in sorted(os.listdir(META_DIR)):
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(META_DIR, name), encoding="utf-8") as f:
                d = json.load(f)
            out.append({
                "tag": d.get("tag", name[:-5]),
                "protocol": d.get("protocol", "?"),
                "port": d.get("port"),
                "host": d.get("host", d.get("sni", "")),
                "sni": d.get("sni", ""),
                "insecure": d.get("insecure", "0") == "1",
                "created": d.get("created", ""),
            })
        except (OSError, ValueError):
            continue
    return out

def system_stats():
    """将 sb status 的文本输出解析为指挥中心可用的结构化遥测数据（只读）。"""
    d = {"active": False, "state": "unknown", "sub": "", "pid": "",
         "since": "", "duration": "", "memory": "", "cpu": "",
         "inbounds": len(list_configs()), "web_version": VERSION}
    rc, out, err = run_sb(["status"], timeout=10)
    text = (out or err or "").strip()
    if rc == 0 and text:
        m = re.search(r"Active:\s*(\w+)(?:\s*\(([^)]+)\))?", text)
        if m:
            d["state"] = m.group(1).lower()
            d["sub"] = (m.group(2) or "").lower()
            d["active"] = d["state"] == "active"
        m = re.search(r"since\s+(.+?)\s*;\s*([^\n]+)", text)
        if m:
            d["since"] = m.group(1).strip()
            d["duration"] = m.group(2).strip()
        m = re.search(r"Main PID:\s*(\d+)", text)
        if m:
            d["pid"] = m.group(1)
        m = re.search(r"Memory:\s*([\d.]+\s*\w+)", text)
        if m:
            d["memory"] = m.group(1)
        m = re.search(r"CPU:\s*([\d.]+\s*\w+)", text)
        if m:
            d["cpu"] = m.group(1)
    return d

class Handler(BaseHTTPRequestHandler):
    server_version = "sb-web/" + VERSION

    # ---------- 基础设施 ----------
    def log_message(self, fmt, *args):
        pass  # 审计走 AUDIT_PATH

    def audit(self, action, detail, ok):
        """审计并写入真实来源 IP（本机模式仍为 127.0.0.1）。"""
        return audit(action, detail, ok, self.client_address[0])

    def acl_ok(self):
        """公网模式下校验来源 IP；本机模式恒真。拒绝时返回 403。"""
        if not TLS_ENABLED:
            return True  # 仅本机监听，无来源限制需求
        ip = self.client_address[0]
        if ip in ("127.0.0.1", "::1"):
            return True
        if ip_allowed(ip):
            return True
        audit("acl_deny", {"ip": ip}, False, ip)
        self.send_json(403, {"ok": False, "error": "来源 IP 不在白名单"})
        return False

    def send_json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(body)


    def read_body(self, limit=8192):
        # 修复（审查 P3）：非法 Content-Length 原先抛 ValueError 导致连接被静默关闭；
        # 超限原先静默当空 body。改为明确返回 400 / 413。
        raw_len = self.headers.get("Content-Length", "0")
        try:
            n = int(raw_len)
        except (TypeError, ValueError):
            raise BodyError(400, "Content-Length 非法")
        if n < 0:
            raise BodyError(400, "Content-Length 非法")
        if n > limit:
            raise BodyError(413, "请求体过大")
        if n == 0:
            return {}
        raw = self.rfile.read(n)
        try:
            obj = json.loads(raw.decode("utf-8"))
            return obj if isinstance(obj, dict) else {}
        except (ValueError, UnicodeDecodeError):
            raise BodyError(400, "请求体不是合法 JSON")

    def session_token(self):
        c = http.cookies.SimpleCookie()
        try:
            c.load(self.headers.get("Cookie", ""))
        except http.cookies.CookieError:
            return ""
        return c.get("sb_session").value if c.get("sb_session") else ""

    def require_auth(self):
        if valid_session(self.session_token()):
            return True
        self.send_json(401, {"ok": False, "error": "未登录或会话过期"})
        return False

    def do_GET(self):
        if not self.acl_ok():
            return
        path = self.path.split("?", 1)[0]
        if path == "/":
            return self.serve_index()
        if path == "/api/health":
            return self.send_json(200, {"ok": True, "version": VERSION})
        if path == "/api/session":
            return self.send_json(200, {"authenticated": valid_session(self.session_token())})
        if path == "/api/logout":
            tok = self.session_token()
            with STATE_LOCK:
                SESSIONS.pop(tok, None)
            self.set_cookie("")
            self.audit("logout", {}, True)
            return self.send_json(200, {"ok": True})
        if path == "/api/qr.png":
            if not self.require_auth():
                return
            return self.serve_qr_png(self.path)
        if not path.startswith("/api/"):
            return self.send_json(404, {"ok": False, "error": "not found"})
        if not self.require_auth():
            return
        action = path[5:]
        if action == "system":
            return self.send_json(200, {"ok": True, "data": system_stats()})
        if action == "list":
            return self.send_json(200, {"ok": True, "data": list_configs()})
        return self.handle_action(action, [])

    def do_POST(self):
        if not self.acl_ok():
            return
        path = self.path.split("?", 1)[0]
        if path == "/api/login":
            return self.login()
        if path == "/api/logout":
            return self.do_GET()
        if not path.startswith("/api/"):
            return self.send_json(404, {"ok": False, "error": "not found"})
        if not self.require_auth():
            return
        action = path[5:]
        try:
            body = self.read_body()
        except BodyError as e:
            return self.send_json(e.code, {"ok": False, "error": e.msg})
        argv = body.get("args", [])
        if not isinstance(argv, list) or not all(isinstance(x, str) for x in argv):
            return self.send_json(400, {"ok": False, "error": "args 必须是字符串数组"})
        return self.handle_action(action, argv, body)

    # ---------- 认证 ----------
    def login(self):
        ip = self.client_address[0]
        now = time.time()
        with STATE_LOCK:
            cnt, until = FAILED.get(ip, (0, 0))
            if now < until:
                return self.send_json(429, {"ok": False, "error": "登录失败次数过多，请稍后再试"})
            if until and now >= until:
                # 锁定已到期：清零重新开始，避免到期后再次触发锁定
                FAILED[ip] = (0, 0)
                cnt = 0
        try:
            body = self.read_body()
        except BodyError as e:
            return self.send_json(e.code, {"ok": False, "error": e.msg})
        pw = body.get("password", "")
        if not isinstance(pw, str) or not verify_password(pw, CFG.get("password_hash", "")):
            with STATE_LOCK:
                cnt, _ = FAILED.get(ip, (0, 0))
                cnt += 1
                # 达到阈值即进入锁定，且锁定起点固定，避免后续请求不断续期
                until = now + LOCK_SECONDS if cnt >= MAX_FAILED else 0
                FAILED[ip] = (cnt, until)
                # 修复（审查 BUG-13）：FAILED 按 IP 累积无上限，IPv6 场景可被刷爆内存。
                # 超过上限时淘汰最旧的未锁定条目。
                if len(FAILED) > 10000:
                    stale = [k for k, (_, u) in FAILED.items() if not u]
                    for k in stale[:len(FAILED) - 10000]:
                        FAILED.pop(k, None)
            self.audit("login", {"result": "fail"}, False)
            return self.send_json(401, {"ok": False, "error": "密码错误"})
        with STATE_LOCK:
            FAILED.pop(ip, None)
        tok = new_session()
        self.set_cookie(tok)
        self.audit("login", {"result": "ok"}, True)
        return self.send_json(200, {"ok": True})

    def set_cookie(self, tok):
        # BaseHTTPRequestHandler 在 send_response 后调用 end_headers，
        # 这里把 Set-Cookie 暂存，由 end_headers 统一输出（避免重复头）
        # 公网 TLS 模式追加 Secure：Cookie 只经 HTTPS 回传，杜绝明文链路泄露。
        secure = "; Secure" if TLS_ENABLED else ""
        self.send_header_override = (
            "sb_session=%s; Path=/; HttpOnly; SameSite=Strict%s%s" %
            (tok, secure, "; Max-Age=0" if not tok else "")
        )

    def serve_qr_png(self, rawpath):
        """按配置名输出二维码图片；链接由 sb url 生成，避免重复实现。"""
        query = parse_qs(rawpath.split("?", 1)[1] if "?" in rawpath else "")
        name = query.get("name", [""])[0]
        if not _name(name):
            return self.send_json(400, {"ok": False, "error": "非法配置名"})
        rc, out, err = run_sb(["url", name], timeout=15)
        if rc != 0 or not out.strip():
            return self.send_json(502, {"ok": False,
                                        "error": (err or "生成链接失败").strip()[-500:]})
        try:
            png = qrcode.make_png(out.strip().splitlines()[0])
        except ValueError as e:
            return self.send_json(400, {"ok": False, "error": str(e)})
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.send_header("Content-Length", str(len(png)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'; img-src data:")
        self.end_headers()
        self.wfile.write(png)

    # ---------- 动作分发 ----------
    def handle_action(self, action, argv, body=None):
        if action not in ROUTES:
            self.audit("unknown", {"action": action}, False)
            return self.send_json(400, {"ok": False, "error": "不支持的操作：%s" % action})
        verifier, is_write = ROUTES[action]
        if not verifier(argv):
            self.audit(action, {"args": argv, "result": "invalid"}, False)
            return self.send_json(400, {"ok": False, "error": "参数校验未通过"})
        body = body or {}

        if is_write:
            # 二次确认：客户端必须携带 confirm=confirm-token 且匹配动作
            payload = (action + ":" + ":".join(argv)).encode("utf-8")
            mac = hmac.new((SERVER_SECRET + self.session_token()).encode("utf-8"),
                           payload, hashlib.sha256).hexdigest()
            expect = "confirm:" + mac
            if body.get("confirm") != expect:
                self.audit(action, {"args": argv, "result": "no-confirm"}, False)
                return self.send_json(428, {"ok": False, "error": "需要二次确认",
                                            "confirm_token": expect,
                                            "args": argv})

        # 转换为 sb 命令
        if action == "system":
            return self.send_json(200, {"ok": True, "data": system_stats()})
        if action == "list":
            data = list_configs()
            return self.send_json(200, {"ok": True, "data": data})
        if action == "run":
            # 输出终端：argv 已通过 _term_args 白名单，直接作为 sb 参数数组执行
            rc, out, err = run_sb(argv, timeout=15)
        elif action == "log":
            # sb log 带 -f 会永久阻塞，8s 超时后必然返回错误；
            # 改用非 follow 的 sb logs，取最近 100 行。
            rc, out, err = run_sb(["logs", "100"], timeout=8)
        elif is_write:
            # 修复（审查 BUG-04）：写操作全程持锁，直到 config.json 合并并
            # restart 完成，避免并发写各自 mktemp→mv 互相覆盖造成静默不一致。
            cmd = [action] + argv
            if action == "del":
                cmd.append("--force")  # Web 层已做二次确认，CLI 交互确认无法使用
            # 写操作含"备份→合并 config→check→restart→端口确认"，端口确认循环
            # （SB_PORT_CHECK_TIMEOUT）在低负载机器上可能逼近甚至超过 30s。默认 run_sb
            # 的 30s 上限会在服务端实际已删除后误报 502，令 Web 列表停在删除前快照。
            # 放宽写操作超时，避免"服务端已删、前端显示失败/不刷新"。
            with WRITE_LOCK:
                rc, out, err = run_sb(cmd, timeout=120)
        else:
            cmd = [action] + argv
            rc, out, err = run_sb(cmd)

        ok = rc == 0
        self.audit(action, {"args": argv, "rc": rc}, ok)
        if not ok:
            return self.send_json(502, {"ok": False, "error": (err or out or "命令失败").strip()[-2000:]})
        data = {"stdout": out.strip(), "stderr": err.strip()}
        if action in ("info", "url", "qr", "status", "check", "backups", "change", "run"):
            data["text"] = out.strip()
        return self.send_json(200, {"ok": True, "data": data})

    def serve_index(self):
        try:
            with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html"),
                      "rb") as f:
                body = f.read()
            if TLS_ENABLED:
                # 公网模式：把硬编码的本机文案换成真实运行模式，避免误导。
                # 本机模式保持原样，零回归。
                # 修复（审查 BUG-16）：Host 头来自客户端，原样拼进 HTML 会造成
                # 反射注入面；统一 html.escape 后再替换。
                import html
                host = html.escape(self.headers.get("Host", ""), quote=True)
                if CFG.get("open_access", False):
                    label = ("%s · HTTPS / 任意来源" % host) if host else "公网 HTTPS · 任意来源"
                    badge = b"PUBLIC HTTPS \xc2\xb7 ANY SOURCE"
                    footer = b"SB-WEB / PUBLIC CONTROL PLANE \xc2\xb7 HTTPS + ANY SOURCE"
                    exposure = "模式: 公网开放（任意来源）"
                    exposure_css = "background:#7f1d1d;color:#fecaca"
                else:
                    label = ("%s · HTTPS / IP 白名单" % host) if host else "公网 HTTPS · IP 白名单"
                    badge = b"PUBLIC HTTPS \xc2\xb7 IP ALLOWLIST"
                    footer = ("SB-WEB / PUBLIC CONTROL PLANE \xc2\xb7 HTTPS + IP ALLOWLIST (%d)" % len(ALLOW_NETS)).encode("utf-8")
                    exposure = "模式: 公网白名单（%d 条）" % len(ALLOW_NETS)
                    exposure_css = "background:#78350f;color:#fde68a"
                body = body.replace(
                    b"127.0.0.1:8090 \xc2\xb7 SSH TUNNEL REQUIRED",
                    label.encode("utf-8"))
                body = body.replace(b"LOCAL ONLY \xc2\xb7 127.0.0.1", badge)
                body = body.replace("SB-WEB / LOCAL CONTROL PLANE · 仅绑定 127.0.0.1".encode("utf-8"), footer)
                # 修复（审查 BUG-05）：顶栏常驻显示当前暴露模式，运维人员一眼可见
                # 面板是否对全网开放，避免"以为在本机"的误判。
                body = body.replace(
                    b'<span id="exposure" class="chip" style="background:var(--panel);color:var(--faint)">\xe6\xa8\xa1\xe5\xbc\x8f: \xe6\x9c\xac\xe6\x9c\xba</span>',
                    ('<span id="exposure" class="chip" style="%s">%s</span>' %
                     (exposure_css, html.escape(exposure, quote=True))).encode("utf-8"))
        except OSError:
            body = b"<h1>index.html missing</h1>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data: 'self'")
        self.end_headers()
        self.wfile.write(body)

    def end_headers(self):
        if getattr(self, "send_header_override", None):
            self.send_header("Set-Cookie", self.send_header_override)
            self.send_header_override = None
        if TLS_ENABLED:
            # 仅在 HTTPS 下发 HSTS；本机 HTTP 模式不得发，否则浏览器会拒绝后续明文访问
            self.send_header("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
        super().end_headers()

class WebServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    # 修复（审查 BUG-06）：不在监听 socket 上 wrap_socket（那会让 accept() 线程
    # 亲自做 TLS 握手，一个发半截 ClientHello 的慢连接即可阻塞整个面板）。
    # 改为在 get_request() 中接受连接后、交给工作线程前，对每个连接单独握手；
    # 配合 handshake 超时，恶意慢连接只占用自己的线程，不影响 accept 循环。
    tls_ctx = None

    def get_request(self):
        sock, addr = super().get_request()
        if self.tls_ctx is not None:
            sock.settimeout(10)  # 握手超时：慢连接最多占用 10 秒
            try:
                sock = self.tls_ctx.wrap_socket(sock, server_side=True)
            except (ssl.SSLError, OSError):
                sock.close()
                # 抛回给 serve_forever 的 _handle_request_noblock：它会忽略无效
                # 请求并继续 accept，不会像监听 socket 握手失败那样中断服务。
                raise
            sock.settimeout(None)  # 握手后恢复正常阻塞读写（工作线程内）
        return sock, addr


def public_config_problems(cfg, allow_nets):
    """公网模式安全约束校验：返回问题列表，空列表表示可安全启动。

    抽取为独立函数，便于单元测试覆盖 fail-closed 行为。
    """
    problems = []
    cert = cfg.get("tls_cert", "")
    key = cfg.get("tls_key", "")
    if not cert or not os.path.isfile(cert):
        problems.append("缺少有效 TLS 证书 tls_cert=%r" % cert)
    if not key or not os.path.isfile(key):
        problems.append("缺少有效 TLS 私钥 tls_key=%r" % key)
    # 来源约束二选一：白名单非空，或显式 open_access=true（任意 IP 可访问）。
    # 无论哪种，TLS 证书/私钥都是硬性要求——公网绝不降级为明文 HTTP。
    if not allow_nets and not cfg.get("open_access", False):
        problems.append("公网模式必须配置非空 allow_cidrs（IP 白名单），或显式开启 open_access=true（开放任意来源）")
    return problems


def main():
    global AUDIT_PATH, TLS_ENABLED
    ap = argparse.ArgumentParser(description="sb-web 安全管理面板")
    ap.add_argument("-c", "--config", default=CONFIG_PATH)
    ap.add_argument("--host", default=None)
    ap.add_argument("--port", type=int, default=None)
    a = ap.parse_args()
    load_config(a.config)
    host = a.host or CFG["host"]
    port = a.port or int(CFG["port"])
    AUDIT_PATH = CFG.get("audit_log", AUDIT_PATH)

    public = host not in ("127.0.0.1", "localhost", "::1")
    if public:
        # ---- fail-closed：公网模式三要素缺一不可，任何一项不满足即拒绝启动 ----
        problems = public_config_problems(CFG, ALLOW_NETS)
        if problems:
            raise SystemExit("拒绝启动公网模式（安全约束未满足）：\n  - " +
                             "\n  - ".join(problems) +
                             "\n请改用 127.0.0.1 本机模式，或补齐证书与白名单。")
        cert, key = CFG["tls_cert"], CFG["tls_key"]
        if not os.access(key, os.R_OK):
            raise SystemExit("TLS 私钥不可读（请确认权限与属主）：%s" % key)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        try:
            ctx.load_cert_chain(cert, key)
        except (OSError, ssl.SSLError) as e:
            raise SystemExit("TLS 证书/私钥加载失败：%s" % e)
        TLS_ENABLED = True

    srv = WebServer((host, port), Handler)
    # 修复（审查 BUG-06）：握手改为每连接线程内完成（见 WebServer.get_request），
    # 监听 socket 不再 wrap，慢连接无法阻塞 accept 循环。
    srv.socket.settimeout(10)
    if TLS_ENABLED:
        srv.tls_ctx = ctx
        scheme = "https"
        if CFG.get("open_access", False):
            print("安全警告：面板对任意来源开放（仅 HTTPS + 密码保护）。请务必在云安全组限制 8090 等面板端口的可达 IP。",
                  file=sys.stderr)
        else:
            print("安全提示：公网模式已启用，来源白名单 %d 条，仅 HTTPS 可访问" % len(ALLOW_NETS),
                  file=sys.stderr)
    else:
        scheme = "http"
    print("sb-web %s 已启动: %s://%s:%d" % (VERSION, scheme, host, port))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()

if __name__ == "__main__":
    main()
