# singbox-secure 安装指南：CLI 版 / Web 面板版

本文只讲安装。命令来自本项目代码：`install.sh`、`sb`、`web/server.py`、`web/setup.py`。
项目位置：`D:\workbuddy\singbox-secure\`，目标环境：Linux VPS（Ubuntu/Debian 为主，amd64/arm64），需 root。

## 0. 先选版本

| 版本 | 适用场景 | 额外代价 |
|---|---|---|
| CLI 版 | 命令行运维、自动化脚本、最小化依赖 | 无图形界面 |
| Web 面板版 | 浏览器查看链接/二维码、增删配置 | 需 Python3；多两步初始化；全量安装后面板公网 HTTPS + 随机端口 |

关键事实：两个版本**共用同一个安装器 `install.sh`**，不是两个独立包。
Web 面板调用同一个 `sb` CLI，安全逻辑（备份 / `sing-box check` / 回滚 / 删除确认）只有一份实现。
安装器检测到 Python3 时会复制 Web 文件，但**不会**生成密码、不会启动监听；只用 CLI 时面板不运行。

## 1. 共用前置条件

- Linux VPS，root 权限（`sudo -i` 后执行）。
- 架构仅 amd64 / arm64；其他架构安装器会拒绝。
- 对外端口放行（如 443、8443 等，按实际入站端口定）。
- 安装器自动安装缺失依赖：`curl`、`openssl`、`tar`、`jq`；自动创建无登录 shell 系统用户 `singbox`。

## 2. 安装核心（两版都必做）

把项目目录上传到服务器任意位置，进入目录后执行以下**任一条**：

```bash
bash install.sh                 # 在线：安装最新版
bash install.sh -v v1.14.8      # 在线：指定版本
bash install.sh --tarball /path/to/sing-box-1.14.8-linux-amd64-glibc.tar.gz   # 离线包
```

安装器行为：
1. 识别 OS/架构，安装缺失依赖。
2. 从 GitHub Releases API 取资产 `digest` 作为 SHA256 基准；下载后强校验，不符即拒绝安装。
3. 核心安装到 `/etc/sing-box/bin/sing-box`，设置 `cap_net_bind_service`。
4. 权限基线：根目录 `750 root:singbox`（服务账号可穿越），`config.json` `640 root:singbox`，私钥 `640`，元数据/备份/脚本目录 `700`。
5. 写入 systemd unit 并启动服务。

在线 / 离线差异：

| 方式 | 命令 | 校验来源 | 限制 |
|---|---|---|---|
| 在线 | `bash install.sh` | GitHub API `asset.digest` | 需能访问 GitHub API |
| 离线 | `bash install.sh --tarball <包路径>` | 仍访问 GitHub API 取 digest | **无网络时无法校验，会拒绝安装**；本地文件名须与资产名完全一致 |

升级（保留配置/证书/备份）：`bash install.sh --update`。

## 3. 版本 A：CLI 版

```bash
# 验证安装
sb version
sb check
systemctl status sing-box --no-pager

# 添加第一个入站（示例），取客户端链接
sb add reality 443 auto www.microsoft.com
sb url reality-443
```

> 在交互终端下，`sb add` 成功后会直接输出**配置详情卡**（协议/地址/端口/ID/流控/SNI/指纹/公钥/链接字段对齐、值高亮），可用 `sb card <name>` 随时再看；`sb info <name>` 仍输出 JSON、`sb url <name>` 仍只输出链接，供脚本与 Web 面板解析。管道/后台捕获时一律纯文本，不输出 ANSI 色码。

添加其它协议（按需）：

```bash
sb add hy2     8443 auto example.com
sb add ss      8388 auto                       # 默认 2022-blake3-aes-128-gcm
sb add ss      8389 auto 2022-blake3-aes-256-gcm
sb add tuic    9443 auto example.com
sb add trojan  10443 auto example.com
sb add vmess   11443 auto example.com /ws
```

参数 `auto` 表示自动生成：端口随机、UUID 随机、密码随机、路径随机。
TLS 类协议（hy2 / tuic / trojan / vmess）使用自签证书，客户端必须开启 `insecure` / `skip-cert-verify`——这放弃了证书身份验证，属于明确的安全代价。

常用管理：

```bash
sb info [name]                     # name 支持 tag / 协议 / 端口 / 协议-端口
sb url  [name]
sb qr   [name]                     # 需 qrencode
sb change <name> <opt> <值|auto>   # opt: port/id/pass/host/path/method；改 port 会同步重命名 tag/文件
sb del <name>                      # 需确认，自动备份
sb backups
sb rollback [id]                   # 默认最近一次
sb status | log | logs [行数] | check | start | stop | restart
sb bbr                             # 需确认
sb uninstall                       # 需输入 DELETE
```

危险操作可用 `--force` 跳过确认，仅用于自动化，误删风险由使用者承担。

**数字快捷键（直接敲数字，无需输入 `sb`）**：安装器已在 `/usr/local/bin/` 建立 `1`–`29` 指向 `sb` 的符号链接，直接输 `3` 即 add ss、`8 ss-443` 即看链接。运行 `sb`（无参数）在交互终端直接打开**编号菜单**（输入编号执行、回车退出）；管道/Cron 场景回退打印帮助，`27` 也可只看编号表。常用：

| 编号 | 命令 | 中文说明 | 编号 | 命令 | 中文说明 |
|---|---|---|---|---|---|
| 1 | add reality | 添加 Reality 入站 | 2 | add hy2 | 添加 Hysteria2 入站 |
| 3 | add ss | 添加 Shadowsocks 2022 入站 | 4 | add tuic | 添加 TUIC v5 入站 |
| 5 | add trojan | 添加 Trojan 入站 | 6 | add vmess | 添加 VMess+WS+TLS 入站 |
| 7 | info | 查看配置详情 | 8 | url | 输出分享链接 |
| 9 | qr | 生成二维码 | 10 | change | 修改配置参数 |
| 11 | del | 删除配置（先备份） | 12 | backup | 创建备份 |
| 13 | backups | 列出备份 | 14 | rollback | 回滚备份 |
| 15 | status | 服务运行状态 | 16 | log | 实时日志 |
| 17 | logs | 最近日志 | 18 | check | 校验配置 |
| 19 | start | 启动服务 | 20 | stop | 停止服务 |
| 21 | restart | 重启服务 | 22 | bbr | 启用 BBR 加速 |
| 23 | update | 更新核心与脚本 | 24 | web setup | 初始化 Web 面板密码 |
| 25 | web start | 启动 Web 面板 | 26 | uninstall | 卸载 sing-box |
| 27 | help | 显示帮助菜单 | 28 | gen | 干跑预览（不落盘） |
| 29 | bin | 原生命令白名单 | 30 | web info | 查看面板地址/端口 |

直接敲 `3` 即 add ss（默认全 auto）；带 name 的可 `8 ss-443`。7/8/9/11 不填 name 时会列出已有配置让你选编号。关键词也可模糊匹配：`8 443`、`sb info VMESS`；多命中会列候选让你选。数字只是命令别名，安全逻辑（确认、备份、check、回滚）完全一致。加 `sb` 前缀（如 `sb 3`）同样有效；卸载时会一并删除这些链接。

两个进阶命令：

```bash
sb gen ss 443 auto          # 只打印 {"inbound":...,"meta":...}，不落盘、不重启
sb bin check -c /etc/sing-box/config.json
sb bin format -c /etc/sing-box/config.json
# 注意：sb bin 禁止 run，避免绕过 systemd 与安全加固
```

## 4. 版本 B：Web 面板版

前置：第 2 节已执行成功，服务器有 `python3`。

```bash
# 1. 初始化密码（交互式，至少 8 位，两次输入）
sb web setup
#    生成 /etc/sing-box/web.json，权限 600

# 2. 启动面板（前台运行，只监听 127.0.0.1:8090）
sb web start
```

在**本地电脑**建立 SSH 隧道，再浏览器访问：

```bash
ssh -L 8090:127.0.0.1:8090 user@你的VPS
# 浏览器打开 http://127.0.0.1:8090
```

自定义端口：

```bash
python3 /etc/sing-box/web/setup.py -p 8091
python3 /etc/sing-box/web/server.py --port 8091
```

手工 `sb web setup` 启动的是本机模式（`127.0.0.1`），需 SSH 隧道访问。若用**全量一键安装**（`onekey.sh`），面板默认已是公网 HTTPS + 任意 IP 可访问 + **每次安装重新随机端口**，VPS 公网 IP 自动识别，本机内网 IP 自动写入证书 SAN；安装完成汇总以浅绿色显示。用 `sb web info`（数字 30）查看公网 IP、局域网 IP、地址与端口；面板密码仅在安装时显示一次，不落明文、之后无法查看。

公网模式有三种来源策略（均强制自签 HTTPS，缺证书服务拒绝启动，绝不降级明文）：

```bash
# 1) 任意 IP 可访问（默认）——务必在云安全组限制面板端口来源
sudo sb web public enable --any --ip 1.2.3.4
# 2) IP 白名单
sudo sb web public enable --allow 1.2.3.4/32 --ip 1.2.3.4
# 3) 收回本机
sudo sb web public disable
sudo systemctl restart sb-web
```

`--ip` 是写入证书 SAN 的 IP；省略时一键安装会自动识别公网 IP，并自动把本机内网 IP（如 `192.168.9.166`）一并写入 SAN，同内网另一台机器可直接用 `https://内网IP:端口` 访问（不再出现“地址不匹配”告警，自签告警仍正常）。可用 `sudo sb web allow add/remove/list` 管理白名单。`sb web info`（或菜单 30）查看公网 IP、局域网 IP、地址与端口，不含密码。一键安装**每次都重新随机**面板端口（20000–60000，且排除上一次端口），可用 `--web-port PORT` 指定。面板密码为 8 位随机，每次安装也重新生成，只以 PBKDF2 哈希存于 `web.json`（0600），不落明文、无法查看，安装时仅显示一次；忘记时直接重跑安装即可，`--reset-web-password` 保留为兼容参数。公网模式为自签证书，浏览器会有安全警告属正常；**任意来源模式下密码是唯一防线**，务必在云安全组仅放行你自己的 IP 访问面板端口。

面板功能：登录后可查看状态/配置列表/链接/详情，**点击「编辑」修改端口、密码、加密方式、域名、路径**（只提交变化项，每项独立备份并通过 `sing-box check` 后重启），**点击「二维码」查看可扫描图片**（后端 `/api/qr.png` 实时生成，纯标准库，不联网），增删配置仍保留二次确认。二维码生成器支持版本 1–15 / 纠错 M，超长链接会明确报错。

长期后台运行：项目已提供实测通过的单元文件 `systemd/sb-web.service`。`web.json` 为 600、面板调用的 `sb` 需 root，故以 root 运行；面板需写 `/etc/sing-box`，因此**不能**启用 `ProtectSystem` / `ReadOnlyPaths`。

```bash
cp systemd/sb-web.service /etc/systemd/system/sb-web.service
systemctl daemon-reload
systemctl enable --now sb-web
systemctl is-active sb-web        # 应输出 active
curl -s http://127.0.0.1:8090/api/health   # {"ok": true, ...}
```

该单元已在 Ubuntu 24.04 + systemd（WSL2）实测：服务 active、监听 `127.0.0.1:8090`、健康检查与首页均返回 200。面板只绑本机，仍需 SSH 隧道从外部访问。

面板能力边界：只读 `status/check/list/url/qr/info/log/backups`；写操作 `add/del`（带二次确认）。
**不含** change、服务控制、BBR、更新——这些仍需 CLI。

## 5. 安装后验证清单

```bash
sb version                                   # CLI 可执行
sb check                                     # 配置校验通过
systemctl is-active sing-box                 # 服务 active
sb add reality 443 auto www.microsoft.com && sb url reality-443
```

Web 版追加：

```bash
curl -s http://127.0.0.1:8090/api/health      # 应返回 {"ok": true, ...}
```

## 6. 风险、收益与未闭环项

| 目标 | 收益 | 代价 / 残余风险 |
|---|---|---|
| 不误删 | `del` 二次确认，变更前自动快照，`rollback` 可恢复 | `--force` 可跳过确认 |
| 不写坏配置 | `sing-box check` 通过才重启，失败自动回滚；重启失败也回滚 | 语义错误（如 SNI 不可达）check 检不出 |
| 降权运行 | `singbox` 无登录 shell + CAP_NET_BIND_SERVICE + systemd 加固 | setcap / systemd / 非 root 启动未在真实 VPS 实测 |
| 供应链校验 | SHA256 对齐 GitHub API `asset.digest` | 依赖 GitHub API 与 HTTPS 可信；纯离线无法校验 |
| Web 便利 | 浏览器操作链接/二维码/增删；安全逻辑复用 CLI | 仅本机监听；审计日志需 logrotate；未做浏览器端到端手工验证 |

测试依据：CLI 37/37（真实 sing-box 1.14.8 核心校验），Web 23/23（HTTP API 层）。
对照：参考脚本 233boy/sing-box 有 98 个未关 issue，`del/ddel` 无确认直删（GitHub API 与项目文档，2026-12-10）。本方案以协议覆盖从 20+ 收缩到 6 为代价，闭合误删、坏配置、提权三类风险。

## 7. 合规

sing-box 为 GPL 开源网络工具。本脚本仅做通用运维管理。使用者须在合法授权的网络与服务器上使用，并遵守所在地法律法规。
