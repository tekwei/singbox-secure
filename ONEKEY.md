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
onekey.sh [-v VERSION] [--reset-web-password] [--web-port PORT] [--web-private]
          [--web-allow CIDR] [--web-ip IP] [--web-domain DOMAIN] [-h|--help]
```

| 参数 | 作用 |
|---|---|
| `-v, --version VERSION` | 指定 sing-box 核心版本，透传给 `install.sh`。**必须带 `v` 前缀**，例如 `-v v1.14.9`；省略则自动安装 latest |
| `--reset-web-password` | 兼容旧用法：每次安装本来就会生成新的 8 位密码（旧密码立即失效；新密码仅显示一次，不落盘） |
| `--web-port PORT` | 指定面板端口（1024–65535）。默认**每次安装都重新随机** 20000–60000，且避开上一次端口 |
| `--web-private` | 退回本机模式 `127.0.0.1:PORT`（默认公网任意 IP 可访问） |
| `--web-allow CIDR` | 改用 IP 白名单模式，可多次；如 `--web-allow 1.2.3.4/32`。与默认"任意来源"二选一 |
| `--web-ip IP` | 写入证书 SAN 的 IP，可多次；缺省自动识别 VPS 公网 IP，并自动并入本机内网 IP |
| `--web-domain DOMAIN` | 写入证书 SAN 的域名，可多次 |
| `-h, --help` | 打印帮助并退出，不执行安装 |

**默认行为：公网 HTTPS + 任意 IP 可访问 + 每次安装都重新随机端口，VPS 公网 IP 自动识别，本机内网 IP 自动写入证书 SAN。** 安装完成汇总以浅绿色显示（重定向到文件时自动去掉颜色码）；装完用 `sb web info`（菜单 30）也能看到公网 IP、局域网 IP、地址与端口；密码仅在装完那一刻显示一次，不落盘、之后无法查看。

示例：

```bash
# 安装指定版本
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) -v v1.14.9

# 重置面板密码（忘记密码时）
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --reset-web-password

# 指定面板端口
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-port 50000

# 只允许自己的 IP 访问（白名单模式）
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-allow 1.2.3.4/32 --web-ip 1.2.3.4

# 只监听本机（再用 SSH 隧道访问）
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-private

# 只看帮助
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --help
```

> 注意：`-v 1.14.9`（不带 `v`）会因上游 tag 不存在而 404。要么写 `-v v1.14.9`，要么省略走 latest。

---

## 4. 六个执行步骤

脚本按 `1/6` 到 `5/6` 打印进度，最后输出汇总。

1. **下载并校验源码**：从固定提交取源码包，校验 `sb` 与 `install.sh` 的 SHA256。任一不符立即中止，防止下载被篡改。依赖安装（apt）与源码下载并行执行，缩短全新 VPS 的安装时间。
2. **安装核心与 CLI**：调用 `install.sh`，从 GitHub Releases 下载 sing-box（断点续传）并用 `asset.digest` 做第二次 SHA256 校验；安装 `/usr/local/bin/sb`、`/etc/sing-box/` 目录树及数字快捷键入口 `1`–`30`。
3. **初始化 Web 面板密码与端口**：生成 8 位纯字母数字随机密码，PBKDF2（20 万次迭代）写入 `/etc/sing-box/web.json`（600），**不保存任何明文文件**；密码经 stdout 传回，仅在本次安装显示一次，之后无法查看。**每次安装都重新随机**分配面板端口（20000–60000，避开占用且排除上一次端口），并把自动识别的 VPS 公网 IP 与本机内网 IP 写入配置；签发证书时两者都进入 SAN，同内网可直接用内网地址访问。
4. **安装并启动服务**：部署 `sb-web.service`，`daemon-reload`，设置 `sing-box`、`sb-web` 开机自启并重启。
4b. **公网模式（默认开启）**：用 openssl 签发自签证书（SAN 含 `--ip`/`--domain`）。默认 `open_access=true`（任意 IP 可访问）；传 `--web-allow` 则改为 `allow_cidrs` 白名单；传 `--web-private` 则跳过本步收回本机。切换绑定为 `0.0.0.0` 并重启 `sb-web`；若启动失败自动回滚到本机模式。
5. **终检**：核对 `sing-box version`、`sing-box check`、两个服务是否 `active`、以及健康检查是否返回正常（本机模式走 `http://127.0.0.1`，公网模式走 `https://127.0.0.1` 并仅在本机自检时跳过证书校验）。任一项失败脚本即报错退出。
6. **汇总输出**：以浅绿色打印版本、**VPS 公网 IP（自动识别）、局域网 IP（已写入 SAN）、面板端口、访问地址、密码**（密码仅此一次），以及云安全组限制来源的提醒。

---

## 5. 安装完成后的输出

默认公网开放模式的输出：

下面整段汇总在终端里以**浅绿色**显示（输出被重定向到文件时自动去掉颜色码）：

```text
========== 安装完成 ==========
sing-box 版本：sing-box version 1.14.9
CLI：sb help（数字快捷键 1-30 可直接敲）
Web 面板：公网 HTTPS（自签证书 + 任意 IP 可访问）
  面板端口：43821
  VPS 公网 IP：1.2.3.4（自动识别）
  局域网 IP：192.168.9.166（已写入证书 SAN）
  访问地址：https://1.2.3.4:43821
  浏览器会提示自签证书警告，属正常，继续访问即可
  【安全提醒】面板对全网开放，密码是唯一防线！
  请在云安全组/防火墙限制 43821/tcp 的来源 IP（强烈建议）
  面板密码：Ab3dE7fG
  【重要】密码只显示这一次，不落盘、之后无法查看，请立即保存！
查看面板地址/端口：sb web info  或管理菜单输入 30
================================
```

端口是随机的（20000–60000），**每次执行一键安装都重新分配，且一定不同于上一次**。**面板密码为 8 位随机，每次安装也重新生成，只显示这一次，不保存明文**：请立即记下；忘记后用 `--reset-web-password` 重跑或直接重跑安装（新密码同样只显示一次）。

---

## 6. 登录 Web 面板

默认安装后即可从任意 IP 访问。用第 5 节输出的地址（或 `sudo sb web info` 重新查看地址/端口），密码用安装时显示的那一次：

```text
=== Web 面板信息 ===
  访问模式：任意 IP（公网开放）
  监听地址：0.0.0.0:43821
  VPS 公网 IP：1.2.3.4
  局域网 IP：192.168.9.166
  访问地址：https://1.2.3.4:43821
  面板密码：不保存明文、无法查看；忘记请用 --reset-web-password 重置（新密码仅显示一次）
```

浏览器打开该 https 地址，自签证书警告属正常，继续访问并输入密码登录。

### 6.1 收紧来源（白名单模式）

传 `--web-allow` 安装，或已装好后切换：

```bash
sudo sb web public enable --allow 1.2.3.4/32 --ip 1.2.3.4
sudo systemctl restart sb-web
sudo sb web allow add 5.6.7.8/32      # 增加来源 IP
sudo sb web allow list                # 查看当前白名单
sudo sb web allow remove 5.6.7.8/32   # 移除来源
```

### 6.2 退回本机模式（--web-private）

```bash
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-private
# 或直接收回本机（不改端口）
sudo sb web public disable && sudo systemctl restart sb-web
# 在本地建隧道访问（端口用 sb web info 查）
ssh -L <面板端口>:127.0.0.1:<面板端口> root@你的VPS
```

管理公网开关：`sudo sb web public enable --any`（开放任意来源）/ `sudo sb web public enable --allow CIDR`（白名单）/ `sudo sb web public disable`（收回本机），每次变更需 `sudo systemctl restart sb-web`。

**安全边界（务必阅读）：** 面板可执行 `add/del/change` 写操作，等价于代理服务完整控制权。默认公网开放模式下，**密码是唯一防线**：①务必在云安全组/防火墙只放行你自己的 IP 访问面板端口；②面板传输强制 HTTPS（缺证书时服务拒绝启动，绝不降级明文）；③密码只以 PBKDF2 哈希存于 `web.json`（0600），不落明文、无法查看，安装/重置时仅显示一次。若改为白名单模式，宽带 IP 变动时需同步更新白名单。安全要求高的场景建议改用 Cloudflare Tunnel（源站零端口暴露）。

---

## 7. 重复执行行为与密码管理

- **重复执行 = 新端口 + 新密码**：每次运行 `onekey.sh` 都会重新生成 8 位随机密码与随机面板端口（排除上一次端口），旧密码立即失效，旧端口不再使用。这样每次安装后的提示都是可直接使用的新地址与新密码。
- **查看地址/端口/IP**：`sudo sb web info`（或菜单 30）查看自动识别的 VPS 公网 IP、局域网 IP、地址与端口；密码不保存明文、无法查看。
- **需要重置密码**：直接重跑安装即可；`--reset-web-password` 保留为兼容参数，新密码仅显示一次，请立即保存。
- **改端口**：加 `--web-port 新端口` 重跑安装（端口被占用会直接报错）；或 `sb web public enable --port 新端口` 后重启（需确认该端口未被占用）。
- **核心版本**：重复执行等同重新安装核心（保留已有配置与备份目录），可以用 `-v` 升级或降级核心；不指定则跟随 latest。

---

## 8. 常见问题

| 现象 | 原因与处理 |
|---|---|
| `ERROR: 需要 root` | 用 root 登录，或在命令前加 `sudo` |
| `ERROR: 无法获取版本 1.14.9 信息` | 版本号漏写 `v`，改用 `-v v1.14.9` |
| `ERROR: sb 校验失败` / `install.sh 校验失败` | 下载被篡改或网络异常，重跑；持续失败检查网络与代理 |
| `ERROR: sing-box 配置检查未通过` | 配置损坏，用 `sb rollback` 回滚到上一个快照后排查 |
| `ERROR: sb-web 服务未运行` | 查看 `journalctl -u sb-web -n 50 --no-pager`，常见为面板端口被占用；端口用 `sb web info` 查 |
| `ERROR: Web 健康检查失败` | 确认 `sb-web` 为 active、面板端口未被占用，再重跑 |
| 忘记面板地址/端口 | `sudo sb web info`（菜单 30）查看；密码不存明文、无法找回 |
| 忘记面板密码 | 用 `--reset-web-password` 重置为新的 8 位密码（仅显示一次）；之后用新密码登录 |
| 浏览器打不开面板 | ①确认云安全组已放行面板端口；②`sb web info` 看实际端口；③确认是 `https://` 而非 `http://` |

服务与日志排查命令（端口用 `sb web info` 查看，下面 `<PORT>` 替换为实际值）：

```bash
systemctl status sing-box sb-web --no-pager
journalctl -u sing-box -u sb-web -n 100 --no-pager
sudo sb web info
curl -sk https://127.0.0.1:<PORT>/api/health   # 公网模式用 -k 跳过自签校验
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
