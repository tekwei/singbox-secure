# onekey.sh 全量一键安装文档

`onekey.sh` 把从零到可用的一次性部署全部串起来：**下载校验源码 → 安装 sing-box 核心与 CLI → 生成 Web 面板密码 → 安装并启动 systemd 服务 → 全项健康检查**。执行完这条命令，CLI 与 Web 面板都已就绪，无需再手动执行 `sb web setup` / `sb web start`。

适合全新 VPS 的一次性部署；已在 Ubuntu 24.04（WSL2）实测通过。

---

## 1. 一行命令（两种方式等价）

用 root 登录 VPS 后执行，或在普通用户命令前加 `sudo`。

**wget 版**

```bash
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
```

**curl 版**

```bash
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
```

> `<(...)` 是 bash 的进程替换，需 bash（Ubuntu/CentOS 默认都是）。脚本不会写入本地磁盘，直接从网络读入执行。

---

## 2. 前置要求

| 项目 | 要求 |
|---|---|
| 权限 | root（脚本第 0 步强制检查，非 root 直接报错退出） |
| 系统 | Linux，systemd（Ubuntu 24.04 已实测；Debian/CentOS/Rocky/Fedora 等应可用） |
| 架构 | `x86_64`（amd64）或 `aarch64`（arm64） |
| 命令 | `bash`、`tar`、`sha256sum`、`python3`，以及 `curl` / `wget` 至少其一 |
| 网络 | 能访问 `github.com`、`raw.githubusercontent.com` 与 SagerNet 的 Release |

缺少 `curl`/`openssl`/`tar`/`jq` 等依赖时，`install.sh` 会尝试用 `apt-get` / `yum` / `dnf` 自动补齐。

---

## 3. 参数

```text
onekey.sh [-v VERSION] [--reset-web-password] [-h|--help]
```

| 参数 | 作用 |
|---|---|
| `-v, --version VERSION` | 指定 sing-box 核心版本，透传给 `install.sh`。**必须带 `v` 前缀**，例如 `-v v1.14.9`；省略则自动安装 latest |
| `--reset-web-password` | 即使 `web.json` 已存在，也重新生成面板密码（旧密码立即失效） |
| `--web-public` | 开启公网 HTTPS 模式（自签证书 + IP 白名单）。**必须至少配一条 `--web-allow`** |
| `--web-allow CIDR` | 公网来源 IP 白名单，可多次；如 `--web-allow 1.2.3.4/32`。强烈建议只填你自己的 IP |
| `--web-ip IP` | 写入证书 SAN 的公网 IP，可多次；缺省自动探测 |
| `--web-domain DOMAIN` | 写入证书 SAN 的域名，可多次 |
| `-h, --help` | 打印帮助并退出，不执行安装 |

示例：

```bash
# 安装指定版本
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) -v v1.14.9

# 重置面板密码（忘记密码时）
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --reset-web-password

# 公网 HTTPS 访问（把 1.2.3.4 换成你自己的公网 IP）
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) \
  --web-public --web-allow 1.2.3.4/32 --web-ip 1.2.3.4

# 只看帮助
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --help
```

> 注意：`-v 1.14.9`（不带 `v`）会因上游 tag 不存在而 404。要么写 `-v v1.14.9`，要么省略走 latest。

---

## 4. 六个执行步骤

脚本按 `1/6` 到 `5/6` 打印进度，最后输出汇总。

1. **下载并校验源码**：从固定提交 `8ed046d` 取源码包，校验 `sb` 与 `install.sh` 的 SHA256。任一不符立即中止，防止下载被篡改。
2. **安装核心与 CLI**：调用 `install.sh`，从 GitHub Releases 下载 sing-box 并用 `asset.digest` 做第二次 SHA256 校验；安装 `/usr/local/bin/sb`、`/etc/sing-box/` 目录树及数字快捷键入口 `1`–`29`。
3. **初始化 Web 面板密码**：生成 20 位纯字母数字随机密码，用 PBKDF2（20 万次迭代）写入 `/etc/sing-box/web.json`（权限 600）。
4. **安装并启动服务**：部署 `sb-web.service`，`daemon-reload`，设置 `sing-box`、`sb-web` 开机自启并重启。
4b. **公网模式（可选）**：仅在传 `--web-public` 时执行。用 openssl 签发含公网 IP 的自签证书（SAN 含 `--ip`/`--domain`），写入 `allow_cidrs` 白名单，切换绑定为 `0.0.0.0` 并重启 `sb-web`；若启动失败自动回滚到安全的本机模式。
5. **终检**：核对 `sing-box version`、`sing-box check`、两个服务是否 `active`、以及健康检查是否返回正常（本机模式走 `http://127.0.0.1`，公网模式走 `https://127.0.0.1` 并仅在本机自检时跳过证书校验）。任一项失败脚本即报错退出。
6. **汇总输出**：打印版本、面板地址、密码与访问方式（本机模式给 SSH 隧道命令，公网模式给 https 地址与白名单）。

---

## 5. 安装完成后的输出

```text
========== 安装完成 ==========
sing-box 版本：sing-box version 1.14.9
CLI：sb help（数字快捷键 1-29 可直接敲）
Web 面板：http://127.0.0.1:8090
面板密码：xxxxxxxxxxxxxxxxxxxx   <<< 仅显示一次，请立即保存
SSH 隧道：ssh -L 8090:127.0.0.1:8090 root@你的VPS
================================
```

**密码只在本次显示一次**，请立即保存。如果忘记密码，可用 `--reset-web-password` 重新生成（见第 3 节）。

---

## 6. 登录 Web 面板

面板只监听本机 `127.0.0.1:8090`，不从公网暴露。在本地电脑建立 SSH 隧道后访问：

```bash
ssh -L 8090:127.0.0.1:8090 root@你的VPS
```

保持隧道窗口打开，浏览器访问 <http://127.0.0.1:8090>，输入第 5 节的密码登录。

### 6.1 公网直接访问（可选，--web-public）

若安装时传了 `--web-public`，面板改为 `0.0.0.0` 监听 + 自签 HTTPS + IP 白名单，无需 SSH 隧道：

```text
Web 面板：公网 HTTPS（自签证书 + IP 白名单 1 条）
  证书：/etc/sing-box/certs/web.crt
  白名单：1.2.3.4/32
  访问：https://你的VPS公网IP:8090
  提醒：务必在云安全组/防火墙仅放行你自己的 IP 访问 8090 端口
```

浏览器会提示自签证书警告，属正常现象，核对证书信息后继续。安装后管理白名单：

```bash
sudo sb web allow add 5.6.7.8/32      # 增加来源 IP
sudo sb web allow list                # 查看当前白名单
sudo sb web allow remove 5.6.7.8/32   # 移除来源
sudo sb web public disable            # 关闭公网，收回 127.0.0.1
sudo systemctl restart sb-web         # 每次变更后重启生效
```

**安全边界：** 面板可执行 `add/del/change` 写操作，等价于代理服务完整控制权。公网模式的安全依赖 IP 白名单（只放行你的 IP）与 HTTPS（防口令窃听）两点。若你的宽带 IP 会变动，需同步更新白名单，否则会被自己锁在外面。安全要求高的场景建议改用 Cloudflare Tunnel（源站零端口暴露）。

---

## 7. 幂等性与密码管理

- **重复执行默认安全**：再次运行 `onekey.sh` 时，若 `web.json` 已存在，脚本会**保留原密码**（输出「沿用 web.json 中已设置的密码」），不会把你锁在外面。
- **需要重置密码**：加 `--reset-web-password`，会生成新密码覆盖旧密码，旧密码立即失效。新密码同样只显示一次。
- **核心版本**：重复执行等同重新安装核心（保留已有配置与备份目录），可以用 `-v` 升级或降级核心；不指定则跟随 latest。

---

## 8. 常见问题

| 现象 | 原因与处理 |
|---|---|
| `ERROR: 需要 root` | 用 root 登录，或在命令前加 `sudo` |
| `ERROR: 无法获取版本 1.14.9 信息` | 版本号漏写 `v`，改用 `-v v1.14.9` |
| `ERROR: sb 校验失败` / `install.sh 校验失败` | 下载被篡改或网络异常，重跑；持续失败检查网络与代理 |
| `ERROR: sing-box 配置检查未通过` | 配置损坏，用 `sb rollback` 回滚到上一个快照后排查 |
| `ERROR: sb-web 服务未运行` | 查看 `journalctl -u sb-web -n 50 --no-pager`，常见为 8090 端口被占用 |
| `ERROR: Web 健康检查失败` | 确认 `sb-web` 为 active、8090 未被占用，再重跑 |
| 忘记面板密码 | 运行带 `--reset-web-password` 的一行命令 |

服务与日志排查命令：

```bash
systemctl status sing-box sb-web --no-pager
journalctl -u sing-box -u sb-web -n 100 --no-pager
curl -s http://127.0.0.1:8090/api/health
```

---

## 9. 与 `bootstrap.sh` 的区别

| | `onekey.sh`（本文） | `bootstrap.sh` |
|---|---|---|
| 核心与 CLI | ✅ | ✅ |
| Web 面板密码 | ✅ 自动生成 | ❌ 需手动 `sb web setup` |
| 启动 Web 服务 | ✅ 自动 | ❌ 需手动 `sb web start` |
| 健康检查 | ✅ 全项终检 | ❌ |
| 适用 | 全新 VPS 一次到位 | 只想装核心、Web 以后再说 |

---

## 10. 相关文档

- 快速安装与命令速查：[README.md](README.md)
- 详细安装步骤、在线/离线方式、systemd 托管：[INSTALL.md](INSTALL.md)
- 与其他方案的对比：[COMPARISON.md](COMPARISON.md)
