#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Web 面板测试：认证、白名单、命令注入防护、确认令牌、只读端点。"""
import hashlib
import importlib.util
import json
import os
import shutil
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import http.cookiejar

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp(prefix="sbweb-test-")
PASS = 0
FAIL = 0

def check(name, cond, extra=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("PASS  " + name)
    else:
        FAIL += 1
        print("FAIL  " + name + ("  " + str(extra) if extra else ""))

# ---------- 构造测试配置 ----------
cfg_path = os.path.join(TMP, "web.json")
pw = "test-password-123456"
salt = "0123456789abcdef"
dk = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 200000).hex()
cfg = {
    "host": "127.0.0.1", "port": 0,
    "sb_bin": os.path.join(TMP, "sb"),
    "session_ttl": 3600, "max_failed": 3,
    "audit_log": os.path.join(TMP, "audit.log"),
    "password_hash": "pbkdf2$200000$%s$%s" % (salt, dk),
}
# 假的 sb：记录调用参数，避免触碰真实系统（跨平台）
call_log = os.path.join(TMP, "calls.log")
fake_py = os.path.join(TMP, "fake_sb.py")
with open(fake_py, "w", encoding="utf-8") as f:
    f.write(
        "import sys,json\n"
        "open(%r,'a',encoding='utf-8').write(' '.join(sys.argv[1:])+'\\n')\n"
        "a=sys.argv[1:]\n"
        "if a and a[0]=='status': print('ACTIVE')\n"
        "elif a and a[0]=='check': print('OK')\n"
        "elif a and a[0] in ('url','info','qr','log','backups'): print('DATA:'+' '.join(a))\n"
        "else: print('DONE')\n" % call_log
    )
if sys.platform == "win32":
    sb_path = os.path.join(TMP, "sb.cmd")
    with open(sb_path, "w", encoding="utf-8") as f:
        f.write('@echo off\n"%s" "%s" %%*\n' % (sys.executable, fake_py))
        cfg["sb_bin"] = sb_path
else:
    with open(cfg["sb_bin"], "w", encoding="utf-8") as f:
        f.write("#!/usr/bin/env python3\n")
        with open(fake_py, encoding="utf-8") as src:
            f.write(src.read())
    os.chmod(cfg["sb_bin"], 0o755)

# 配置写入文件（sb_bin 可能已在上方改写）
with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f)

# 载入 server 模块
spec = importlib.util.spec_from_file_location("sbweb", os.path.join(HERE, "server.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.AUDIT_PATH = cfg["audit_log"]
mod.load_config(cfg_path)

from http.server import HTTPServer
srv = HTTPServer(("127.0.0.1", 0), mod.Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
BASE = "http://127.0.0.1:%d" % port
jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

def req(path, data=None, use_auth=True):
    body = json.dumps(data).encode() if data is not None else None
    r = urllib.request.Request(BASE + path, data=body,
                               headers={"Content-Type": "application/json"},
                               method="POST" if body is not None else "GET")
    try:
        with opener.open(r, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode())

# ---------- 测试 ----------
st, j = req("/api/health")
check("健康检查", st == 200 and j["ok"])

st, j = req("/api/status")
check("未登录拒绝访问", st == 401)

st, j = req("/api/login", {"password": "wrong-password"})
check("错误密码被拒绝", st == 401)

st, j = req("/api/login", {"password": pw})
check("正确密码登录", st == 200 and j["ok"])

st, j = req("/api/session")
check("会话保持", st == 200 and j["authenticated"])

st, j = req("/api/status", {})
check("只读 status 可用", st == 200 and j["ok"] and "ACTIVE" in j["data"]["stdout"])

st, j = req("/api/check", {})
check("只读 check 可用", st == 200 and j["ok"])

# 指挥中心遥测接口：返回结构化字段，供状态灯/运行时间/内存显示
st, j = req("/api/system", {})
check("遥测 system 可用", st == 200 and j["ok"] and
      all(k in j.get("data", {}) for k in
          ("active", "state", "pid", "duration", "memory", "cpu", "inbounds", "web_version")), j)
check("遥测字段类型正确", isinstance(j["data"]["active"], bool) and
      isinstance(j["data"]["inbounds"], int))

# 日志接口必须走非 follow 的 sb logs，否则实际部署中必然超时
st, j = req("/api/log", {})
calls_now = open(call_log, encoding="utf-8").read()
check("日志接口非阻塞", st == 200 and "logs 100" in calls_now, (st, calls_now[-120:]))

st, j = req("/api/list")
check("配置列表可读（空目录）", st == 200 and isinstance(j["data"], list))

# 白名单：未知动作
st, j = req("/api/run_shell", {"args": []})
check("未知动作被拒绝", st == 400)

# 命令注入：参数含 shell 元字符
st, j = req("/api/add", {"args": ["hy2", "auto;touch /tmp/pwned", "auto", "example.com"]})
check("注入参数被白名单拒绝", st == 400, j)

# 路径穿越
st, j = req("/api/vmess", {"args": ["auto", "auto", "example.com", "/../../etc"]})
check("路径穿越被拒绝", st in (400, 404))

# 写操作需要二次确认
st, j = req("/api/del", {"args": ["hy2-8443"]})
check("删除需二次确认", st == 428 and "confirm_token" in j, j)

token = j.get("confirm_token", "")
st, j = req("/api/del", {"args": ["hy2-8443"], "confirm": "wrong"})
check("错误确认令牌被拒绝", st == 428)

st, j = req("/api/del", {"args": ["hy2-8443"], "confirm": token})
check("正确确认令牌执行删除", st == 200 and j["ok"], j)

# 确认令牌绑定参数（换个目标应失败）
st, j = req("/api/del", {"args": ["ss-8388"]})
token2 = j.get("confirm_token", "")
check("确认令牌与目标绑定", token2 != token)

# 确认令牌绑定会话：退出后重新登录，同参数令牌必须变化
req("/api/logout")
req("/api/login", {"password": pw})
st, j = req("/api/del", {"args": ["ss-8388"]})
check("确认令牌绑定会话", j.get("confirm_token", "") != token2)

# 审计日志写入
check("审计日志已写入", os.path.exists(cfg["audit_log"]) and
      os.path.getsize(cfg["audit_log"]) > 0)

# 审计不得泄露密码
secret = "SUPERSECRET-audit-leak-xyz"
st, j = req("/api/add", {"args": ["hy2", "8443", secret, "example.com"]})
if st == 428:
    req("/api/add", {"args": ["hy2", "8443", secret, "example.com"],
                     "confirm": j["confirm_token"]})
audit_text = open(cfg["audit_log"], encoding="utf-8").read()
check("审计日志不记录密码", secret not in audit_text and "***" in audit_text)

# 实际调用的 sb 命令无 shell 元字符
calls = open(call_log, encoding="utf-8").read()
check("sb 调用未含注入载荷", "touch" not in calls and ";rm" not in calls, calls[-200:])

# 编辑配置：路由白名单与参数校验
st, j = req("/api/change", {"args": ["ss-8388", "port", "99999"]})
check("编辑端口非法参数被拒绝", st == 400, j)
st, j = req("/api/change", {"args": ["ss-8388", "pass", "x';rm -rf /"]})
check("编辑密码注入被拒绝", st == 400, j)
st, j = req("/api/change", {"args": ["ss-8388", "bogus", "1"]})
check("编辑未知字段被拒绝", st == 400, j)
st, j = req("/api/change", {"args": ["ss-8388", "port", "8389"]})
check("编辑需要二次确认", st == 428 and "confirm_token" in j, j)
st, j = req("/api/change", {"args": ["ss-8388", "port", "8389"],
                            "confirm": j.get("confirm_token", "")})
check("编辑确认后执行", st == 200 and j["ok"], j)
check("编辑调用参数正确", "change ss-8388 port 8389" in open(call_log, encoding="utf-8").read())

# 审计日志不得泄露编辑时提交的密码
edit_secret = "EDIT-SECRET-audit-leak-xyz"
st, j = req("/api/change", {"args": ["ss-8388", "pass", edit_secret]})
if st == 428:
    req("/api/change", {"args": ["ss-8388", "pass", edit_secret], "confirm": j["confirm_token"]})
check("编辑密码不写入审计日志",
      edit_secret not in open(cfg["audit_log"], encoding="utf-8").read())

# 二维码图片接口：未登录拒绝，登录后返回 PNG
def req_png(path):
    r = urllib.request.Request(BASE + path)
    try:
        with opener.open(r, timeout=5) as resp:
            return resp.status, resp.headers.get("Content-Type", ""), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Content-Type", ""), e.read()

anon = urllib.request.build_opener()
try:
    anon.open(BASE + "/api/qr.png?name=ss-8388", timeout=5)
    anon_st = 200
except urllib.error.HTTPError as e:
    anon_st = e.code
check("二维码接口需要登录", anon_st == 401, anon_st)
st, ct, body = req_png("/api/qr.png?name=ss-8388")
check("二维码接口返回 PNG", st == 200 and ct.startswith("image/png") and
      body.startswith(b"\x89PNG\r\n\x1a\n"), (st, ct, body[:16]))
st, ct, body = req_png("/api/qr.png?name=../etc/passwd")
check("二维码接口拒绝非法名称", st == 400)

# --- 第四次审查修复项 ---
# P2-1：path=auto 应被后端放行（前端空值统一补 auto）
st, j = req("/api/change", {"args": ["vmess-11443", "path", "auto"]})
check("change path=auto 不再 400", st != 400, (st, j))
# P3：非法 Content-Length 与超大请求体应明确返回 400/413，而非静默断连
import http.client as _hc
_sess = next((c.value for c in jar if c.name == "sb_session"), "")
def raw_post(path, cl, body_bytes):
    c = _hc.HTTPConnection("127.0.0.1", port, timeout=5)
    c.putrequest("POST", path)
    c.putheader("Content-Type", "application/json")
    c.putheader("Cookie", "sb_session=" + _sess)
    c.putheader("Content-Length", cl)
    c.endheaders()
    if body_bytes: c.send(body_bytes)
    r = c.getresponse(); code = r.status; r.read(); c.close(); return code
raw_cl = str(cfg["port"])
st_bad = raw_post("/api/check", "not-a-number", b"{}")
check("非法 Content-Length 返回 400", st_bad == 400, st_bad)
st_big = raw_post("/api/check", "99999", b"{}")
check("超大请求体返回 413", st_big == 413, st_big)

# ---------- Web 端增强：标识重命名 + 终端只读白名单 ----------
st, j = req("/api/change", {"args": ["vmess-11443", "name", "my-node"]})
if st == 428:
    st, j = req("/api/change", {"args": ["vmess-11443", "name", "my-node"],
                                "confirm": j.get("confirm_token", "")})
check("change name 合法标识被接受", st == 200, (st, j))
check("change name 调用参数正确",
      "change vmess-11443 name my-node" in open(call_log, encoding="utf-8").read())
for bad in ("Bad_Name", "has.dot", "-lead", "x" * 33, "中文"):
    st, j = req("/api/change", {"args": ["vmess-11443", "name", bad]})
    check("change name 拒绝非法标识 %s" % bad[:10], st == 400, (st, j))

st, j = req("/api/run", {"args": ["check"]})
check("终端 check 可执行", st == 200 and "OK" in str(j), (st, j))
st, j = req("/api/run", {"args": ["version"]})
check("终端 version 可执行", st == 200, (st, j))
st, j = req("/api/run", {"args": ["logs", "20"]})
check("终端 logs 20 可执行", st == 200, (st, j))
for bad_args in ([], ["logs", "0"], ["logs", "1001"], ["logs", "abc"],
                 ["del", "ss-8388"], ["add", "ss", "auto"], ["run", "check"],
                 ["change", "x", "name", "y"], ["info", "../etc/passwd"], ["status", "extra"]):
    st, j = req("/api/run", {"args": bad_args})
    check("终端拒绝越界命令 %s" % " ".join(bad_args)[:24], st == 400, (st, j))

# 退出登录
st, j = req("/api/logout")
check("退出登录", st == 200)
st, j = req("/api/status")
check("退出后访问被拒绝", st == 401)
st, ct, body = req_png("/api/qr.png?name=ss-8388")
check("退出后二维码接口拒绝", st == 401)

# 端口绑定：确认默认仅 127.0.0.1（本机模式零回归）
check("默认服务仅绑定 127.0.0.1", srv.server_address[0] == "127.0.0.1")

# ---------------- 公网模式（fail-closed + TLS 加固）----------------
# 1) fail-closed：缺证书/缺私钥/空白名单，任一不满足都必须拒绝启动
problems = mod.public_config_problems({}, [])
check("公网模式无证书无白名单被拒绝（3 项问题）", len(problems) == 3, problems)

cert_f = os.path.join(TMP, "t.crt")
key_f = os.path.join(TMP, "t.key")
with open(cert_f, "w") as f:
    f.write("dummy")
with open(key_f, "w") as f:
    f.write("dummy")
problems = mod.public_config_problems({"tls_cert": cert_f, "tls_key": key_f}, [])
check("公网模式有证书但空白名单仍被拒绝", len(problems) == 1, problems)
problems = mod.public_config_problems(
    {"tls_cert": cert_f, "tls_key": key_f}, mod.parse_cidrs(["203.0.113.7/32"]))
check("公网模式证书与白名单齐全可启动", len(problems) == 0, problems)
# 开放模式：open_access=true 时无白名单也可启动（但仍必须有证书）
problems = mod.public_config_problems(
    {"tls_cert": cert_f, "tls_key": key_f, "open_access": True}, [])
check("开放模式有证书无白名单可启动", len(problems) == 0, problems)
problems = mod.public_config_problems({"open_access": True}, [])
check("开放模式无证书仍被拒绝（不降级明文）", len(problems) == 2, problems)

# 2) CIDR 白名单判定
orig_nets = mod.ALLOW_NETS
mod.ALLOW_NETS = mod.parse_cidrs(["203.0.113.7/32", "198.51.100.0/24"])
check("CIDR 精确到单 IP 放行", mod.ip_allowed("203.0.113.7"))
check("CIDR 网段内 IP 放行", mod.ip_allowed("198.51.100.88"))
check("CIDR 拒绝网段外 IP", not mod.ip_allowed("8.8.8.8"))
check("CIDR 拒绝非法 IP 字符串", not mod.ip_allowed("not-an-ip"))
mod.ALLOW_NETS = []
check("空白名单拒绝所有（fail-closed）", not mod.ip_allowed("203.0.113.7"))
# 开放模式：CFG.open_access=true 时任意 IP 放行（白名单为空也不拦）
orig_cfg = mod.CFG
mod.CFG = {"open_access": True}
check("开放模式放行任意来源 IP", mod.ip_allowed("8.8.8.8"))
check("开放模式放行非法来源字符串", mod.ip_allowed("not-an-ip"))
mod.CFG = orig_cfg
mod.ALLOW_NETS = orig_nets

# 3) TLS 模式下 Secure Cookie + HSTS
mod.TLS_ENABLED = True
lr = opener.open(urllib.request.Request(
    BASE + "/api/login",
    data=json.dumps({"password": pw}).encode(),
    headers={"Content-Type": "application/json"}), timeout=5)
cookie_hdr = lr.headers.get("Set-Cookie", "")
hsts_hdr = lr.headers.get("Strict-Transport-Security", "")
check("TLS 模式 Cookie 带 Secure", "Secure" in cookie_hdr, cookie_hdr)
check("TLS 模式下发 HSTS 头", "max-age" in hsts_hdr, hsts_hdr)
req("/api/logout")
mod.TLS_ENABLED = False
lr = opener.open(urllib.request.Request(
    BASE + "/api/login",
    data=json.dumps({"password": pw}).encode(),
    headers={"Content-Type": "application/json"}), timeout=5)
cookie_hdr = lr.headers.get("Set-Cookie", "")
hsts_hdr = lr.headers.get("Strict-Transport-Security", "")
check("本机模式 Cookie 不带 Secure", "Secure" not in cookie_hdr, cookie_hdr)
check("本机模式不下发 HSTS 头", not hsts_hdr, hsts_hdr)
req("/api/logout")

# 4) 公网模式首页文案替换（不再显示误导性的 127.0.0.1）
mod.TLS_ENABLED = True
r = opener.open(urllib.request.Request(BASE + "/"), timeout=5)
page = r.read().decode("utf-8")
check("公网首页不显示 SSH TUNNEL 文案", "SSH TUNNEL REQUIRED" not in page)
check("公网首页显示 IP ALLOWLIST 文案", "IP ALLOWLIST" in page)
check("公网首页侧栏不再写 127.0.0.1", "LOCAL ONLY · 127.0.0.1" not in page)
# 开放模式首页文案：显示 ANY SOURCE 而非白名单
mod.CFG = {"open_access": True}
r = opener.open(urllib.request.Request(BASE + "/"), timeout=5)
page_open = r.read().decode("utf-8")
check("开放模式首页显示 ANY SOURCE", "ANY SOURCE" in page_open)
check("开放模式首页不显示 IP ALLOWLIST", "IP ALLOWLIST" not in page_open)
mod.CFG = orig_cfg
mod.TLS_ENABLED = False

# 5) 前端样式与 SNI/域名候选项（静态检查，避免只改后端漏掉页面）
html = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html"),
            encoding="utf-8").read()
check("选中文本为白底深字", "::selection{background:#ffffff;color:#05090f}" in html)
check("SNI/域名常用候选已定义", "HOST_PRESETS=[" in html and "www.microsoft.com" in html
      and "www.cloudflare.com" in html and "www.baidu.com" in html)
check("全字段预设表已定义", "const FIELD_PRESETS={" in html
      and "port:['auto'" in html and "uuid:['auto']" in html and "pass:['auto']" in html
      and "path:['/ws'" in html and "method:['2022-blake3-aes-128-gcm'" in html)
check("预设查找函数已定义", "function presetsFor(k){return FIELD_PRESETS[k]||['auto'];}" in html)
check("新增表单全字段套用下拉箭头", "hostCombo('<input id=\"f-'+k+'\" value=\"'+esc(v)+'\">',presetsFor(k))" in html
      and "k==='method'" not in html)
check("编辑表单普通字段套用下拉箭头", "hostCombo(inp,presetsFor(key))" in html)
check("编辑表单密钥字段套用下拉箭头且不回显明文",
      "hostCombo(inp,['auto'])" in html and "data-old=\"\" value=\"\"" in html
      and "autocomplete=\"new-password\"" in html)
check("加密方式编辑改为下拉箭头", "hostCombo(inp,opts)" in html
      and "'<select id=\"e-'" not in html)
check("下拉箭头控件与事件委托已定义", "function hostCombo(" in html
      and "function bindHostCombo(" in html and "bindHostCombo();renderTabs()" in html
      and "host-combo-arrow" in html and "host-combo-menu" in html)
check("空预设字段不渲染箭头", "if(!list.length)return inputHtml;" in html)
check("旧 datalist 实现已移除", "list=\"host-presets\"" not in html
      and "datalist" not in html and "ensureHostPresets" not in html)

# ---------- 删除即时刷新（节点矩阵残留修复） ----------
# 根因：写操作（del）事务耗时可能超过后端超时 → 前端 catch 不刷新列表，
# 服务端 meta 已删但视图停留在删除前快照，需刷新/重新登录才消失。
check("list GET 带免缓存旁路", "opts.noCache?('?t='+Date.now()):''" in html
      and "api('list',{noCache:true})" in html)
check("列表渲染已抽为可复用函数", "function renderRows()" in html and "renderRows();" in html)
check("删除采用乐观移除并即时重绘",
      "S.rows.splice(idx,1)[0]" in html and "if(removed)renderRows();" in html)
check("删除失败回滚该行", "S.rows.splice(idx<0?S.rows.length:idx,0,removed)" in html)
check("删除后 finally 无条件对账服务端",
      "}finally{" in html and "endWrite();await refreshAll();" in html)
# 后端写操作超时放宽，避免服务端已删却误报 502
server_src = open(os.path.join(HERE, "server.py"), encoding="utf-8").read()
check("写操作超时放宽至120s", "run_sb(cmd, timeout=120)" in server_src)

# ---------- 部署/编辑即时刷新 + 防重复提交（重复节点修复） ----------
# 根因：写事务耗时长且无串行锁，用户重复点确认 → auto 端口每次不同 → 累积多个相同节点；
#       且失败/超时分支不刷新，视图停留在旧快照，进一步诱导重复点击。
check("矩阵按 tag 去重兜底（防重复节点）",
      "const seen=Object.create(null);" in html and
      "const rows=S.rows.filter(r=>" in html and
      "if(!k||seen[k])return false;seen[k]=1;return true;" in html)
check("写操作串行锁已定义",
      "function tryBeginWrite()" in html and "if(S.busy)" in html and
      "S.busy=true;return true;" in html and "function endWrite(){S.busy=false;}" in html)
check("统一对账函数已定义", "async function refreshAll()" in html and
      "await Promise.all([loadList(),loadSystem()])" in html)
check("部署路径加写锁+忙碌反馈+无条件对账",
      "async function doAdd(){" in html and
      "if(S.busy){show('上一个操作仍在执行，请稍候…',false);return;}" in html and
      "show('正在部署，事务含重启与端口校验，请稍候…',true);" in html and
      "finally{endWrite();await refreshAll();}" in html)
check("编辑路径加写锁+无条件对账",
      "if(!tryBeginWrite())return;" in html and
      "endWrite();show('没有需要保存的变化',false);return;" in html)
check("删除路径加写锁+统一对账",
      "async function askDel(name){" in html and
      "if(S.busy){show('上一个操作仍在执行，请稍候…',false);return;}" in html)

srv.shutdown()
shutil.rmtree(TMP, ignore_errors=True)
print("\nWeb 测试结果：PASS=%d FAIL=%d" % (PASS, FAIL))
sys.exit(1 if FAIL else 0)
