# singbox-secure

安全优先的 sing-box 管理方案：一个 CLI + 一个 Web 面板，面向 Linux VPS（Ubuntu 24.04 已实测）。

## 为什么选它

- 六协议：Reality、Hysteria2、Shadowsocks 2022、TUIC v5、Trojan、VMess over WS + TLS。
- 所有变更走事务：`备份 → 修改 → sing-box check → restart`；校验或重启失败自动回滚。
- 删除需确认；每次操作自动留快照，可随时 `rollback`。
- 服务以独立无登录用户 `singbox` 运行，systemd 加固，仅授予 `cap_net_bind_service`。
- 核心下载用 GitHub Releases 的 `asset.digest` 做 SHA256 校验，不匹配就拒绝安装。
- Web 面板默认公网 HTTPS 访问、端口随机分配，密码 PBKDF2 存储，危险操作需二次确认令牌。
- 支持数字快捷键 `1`–`30`，直接敲数字即可调用命令（`30` 查看面板地址/端口）。

## 安装

需要 root 权限。**全量一键安装**（推荐，一次跑完整个流程）：

```bash
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
```

或：

```bash
bash <(curl -fsSL https://github.com/tekwei/singbox-secure/raw/main/onekey.sh)
```

它会依次完成：下载并校验源码 → 安装 sing-box 核心与 CLI（核心 SHA256 二次校验）→ 生成 Web 面板 8 位随机密码并**随机分配面板端口**（20000–60000）→ 开启公网 HTTPS（自签证书，任意 IP 可访问）→ 安装并启动 `sing-box`、`sb-web` 两个服务 → 版本/配置/服务/HTTP 全项健康检查。结束时显示**面板端口、访问地址与密码**（密码**仅此一次**，不落盘、之后无法查看，请立即保存），并提示在云安全组限制端口来源。重复执行保留原端口、原密码不留存（哈希无法反推）；忘记密码用 `--reset-web-password` 重置为新的 8 位密码，指定版本加 `-v v1.14.9`，只装本机模式加 `--web-private`，改用 IP 白名单加 `--web-allow CIDR`。

如果只想装核心和 CLI（不启用 Web 面板），用轻量的 bootstrap：

```bash
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/bootstrap.sh)
```

也可以下载源码后安装：

```bash
git clone https://github.com/tekwei/singbox-secure.git
cd singbox-secure
sudo bash install.sh
```

一行命令版会下载固定提交的源码包，校验 `sb` 与 `install.sh` 的 SHA256 后再执行安装。指定版本或离线安装见 [INSTALL.md](INSTALL.md)。

## 快速开始

```bash
# 添加一个 Reality 入站并取客户端链接
sudo sb add reality 443 auto www.microsoft.com
sudo sb url reality-443

# 改端口（tag 和文件名会同步变成 reality-8443）
sudo sb change reality-443 port 8443

# 查看 / 备份 / 回滚
sudo sb info
sudo sb backup
sudo sb rollback
```

常用命令：

| 命令 | 作用 |
|---|---|
| `sb add <协议> [参数]` | 添加入站（协议：reality/hy2/ss/tuic/trojan/vmess） |
| `sb info [名称]` | 查看元数据，支持 tag / 协议 / 端口匹配 |
| `sb url [名称]` | 输出客户端分享链接 |
| `sb qr [名称]` | 终端二维码（需 `qrencode`） |
| `sb change <名称> <字段> <值>` | 修改 port/id/pass/host/path/method |
| `sb del <名称>` | 删除配置，需确认，先备份 |
| `sb status / check / restart` | 服务状态 / 配置校验 / 重启 |
| `sb backups / rollback` | 列出备份 / 回滚 |
| `sb web setup / web start` | 初始化密码 / 启动 Web 面板 |

不输入 `sb` 前缀也可以：直接敲菜单数字，例如 `3` 添加 Shadowsocks。

## Web 面板

全量一键安装后，面板默认以**公网 HTTPS + 任意 IP 可访问**运行；VPS 公网 IP 自动识别，本机内网 IP 自动写入证书 SAN（同内网可直接用内网地址访问），**每次安装都重新随机端口并生成新密码**。安装完成汇总以浅绿色显示。查看地址与端口：

```bash
sudo sb web info        # 或管理菜单输入 30
```

输出示例：

```
=== Web 面板信息 ===
  访问模式：任意 IP（公网开放）
  监听地址：0.0.0.0:43821
  VPS 公网 IP：1.2.3.4
  局域网 IP：192.168.9.166
  访问地址：https://1.2.3.4:43821
  面板密码：不保存明文、无法查看；忘记请用 --reset-web-password 重置（新密码仅显示一次）
```

浏览器访问该地址，自签证书会有安全警告，属正常现象，继续访问即可。面板可查看节点列表、链接和二维码，也能调用与 CLI 相同的变更逻辑。

### 查看端口 / 重置密码

密码只以哈希存储、**不落明文、无法查看**：忘记时直接重跑安装即可（每次安装都生成新密码与新端口，旧密码立即失效）；`--reset-web-password` 保留为兼容参数，新密码只在那一刻显示一次，请立即保存。

```bash
sudo sb web info                          # 查看面板地址、端口（仅 root，不含密码）
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-port 50000
                                          # 指定面板端口（重跑安装，原端口被替换）
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --reset-web-password
                                          # 重置为新的 8 位随机密码（仅显示一次）
```

### 收紧来源 / 退回本机

默认对任意 IP 开放。若只允许自己的 IP 访问，改用白名单模式：

```bash
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-allow 1.2.3.4/32 --web-ip 1.2.3.4
sudo sb web allow add 5.6.7.8/32          # 增加来源
sudo sb web allow list                    # 查看白名单
sudo sb web allow remove 5.6.7.8/32       # 移除来源
```

或完全退回仅本机监听（再配合 SSH 隧道）：

```bash
bash <(wget -qO- https://github.com/tekwei/singbox-secure/raw/main/onekey.sh) --web-private
ssh -L <面板端口>:127.0.0.1:<面板端口> user@你的VPS
```

管理公网开关：`sudo sb web public enable --any`（开放） / `sudo sb web public enable --allow CIDR`（白名单） / `sudo sb web public disable`（收回本机），改完需 `sudo systemctl restart sb-web`。

**风险提示（务必阅读）：** 面板可执行 `add/del/change` 等写操作，等价于代理服务的完整控制权。默认公网开放模式下，**面板密码是唯一防线**，请务必：①在云安全组/防火墙只放行你自己的 IP 访问面板端口；②妥善保存安装时显示的 8 位密码（不落盘、忘记只能 `--reset-web-password` 重置）；③更稳妥的方案是用 Cloudflare Tunnel 等零端口暴露方案。若改为白名单模式，宽带 IP 变动时需同步更新白名单，否则会把自己锁在外面。

## 客户端常见问题

### v2rayN 长期开着 TUN，导入链接后不能直接上网，关闭再打开 TUN 才生效

这是 **v2rayN 客户端自身的行为**，不是服务端配置或分享链接的问题。本方案生成的链接只描述节点本身（地址、端口、协议、认证参数），**不包含"让客户端接管路由"的指令**，也不会告诉 v2rayN 重建 TUN。

TUN 常开时导入新节点，v2rayN 不会自动刷新 TUN 路由表和核心配置（尤其是"代理服务器地址直连绕过"规则）。新节点的服务器地址没被加入绕过列表，发往代理服务器的流量又被 TUN 截获，形成环路，所以表现为"连上了但上不了网"。关闭再打开 TUN 会重建这些规则，于是恢复正常。

推荐操作顺序：

1. 导入链接后，先选中新节点（右键 → 设为活动节点 / 双击）。
2. 关闭 TUN，等虚拟网卡移除后重新打开 TUN。
3. 或换个顺序：先关闭 TUN → 导入并选中节点 → 再打开 TUN。

如果 v2rayN 提供"重启核心 / 重启服务"按钮，也可代替第 2 步；但**切换一次 TUN 是最可靠的方式**。这个问题在 Clash Verge、sing-box 客户端上表现不同，根源都是客户端路由接管规则需要在切换节点后重建。

## 目录与文档

- 安装目录：`/etc/sing-box/`（`config.json`、`inbounds/`、`meta/`、`certs/`、`backups/`）。
- 全量一键安装完整用法（参数、步骤、排错）：[ONEKEY.md](ONEKEY.md)
- 详细安装步骤、在线/离线方式、systemd 托管：[INSTALL.md](INSTALL.md)

## 注意

- 自签证书浏览器会提示不安全，属正常；客户端需开启 `insecure` / `skip-cert-verify`。
- 面板默认对公网开放，密码是唯一防线：务必在云安全组限制面板端口来源，或改用 `--web-allow` / `--web-private`。
- 面板密码只以 PBKDF2 哈希存于 `web.json`（0600），不落明文、无法查看；安装/重置时显示一次，忘记请用 `--reset-web-password` 重置。
- 测试：`bash tests/test.sh`（CLI）、`python3 web/test_web.py`（Web）。

## License

MIT，见 [LICENSE](LICENSE)。
