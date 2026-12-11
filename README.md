# singbox-secure

安全优先的 sing-box 一键安装与管理脚本（CLI）。定位：Linux VPS，六项协议，变更可回滚。

## 1. 目标、收益、成本（先看这个）

| 目标 | 可验证收益 | 代价 |
|---|---|---|
| 杜绝无确认删除 | `del` 默认需交互确认；`--force` 仅用于自动化 | 每次删除多一步 |
| 配置可回滚 | 每次 add/change/del 前自动快照到 `backups/` | 每配置约数 KB |
| 阻止写坏配置 | 变更走 `sing-box check`，通过才 `systemctl restart`；失败自动回滚 | 一次校验约百毫秒 |
| 降低提权面 | 独立无登录 shell 用户 `singbox` + `CAP_NET_BIND_SERVICE` + systemd 加固 | 需要 systemd |
| 供应链校验 | 下载资产用 GitHub API `asset.digest` 校验 SHA256，不符即拒绝 | 依赖 GitHub API 可达 |

对照数据：参考脚本 233boy/sing-box 有 98 个未关 issue，且 `del`/`ddel` 无确认直接删除（来源：GitHub API 与文档，2026-12-10）。本方案闭合这两类风险，协议数从 20+ 收缩到 6。

## 2. 与现成方案的取舍

| 方案 | Star | 最后 push | 形态 |
|---|---:|---|---|
| 233boy/sing-box | 5848 | 2026-11-02 | CLI，20+ 协议，无删除确认 |
| alireza0/s-ui | 10456 | 2026-12-04 | Web 面板 |
| A-Zuro/Secret-Sing-Box | 250 | 2026-11-23 | CLI + NGINX/HAProxy |
| 本方案 | - | - | CLI，6 协议，安全优先 |

数据来源：GitHub API，2026-12-10。若你需要完整协议覆盖或图形界面，优先用上表现成方案，不要重复造轮子。

## 3. 安装：两个版本

两个版本共用同一个安装器 `install.sh`，区别只在安装后是否初始化并启动 Web 面板。
CLI 版适合只用命令行/自动化运维；Web 面板版适合需要浏览器查看链接、二维码和增删配置。
Web 面板不是独立二进制，它调用同一个 `sb` CLI，因此安全逻辑只有一份实现。

### 3.1 CLI 版（最小安装）

```bash
# 1. 把项目目录放到服务器任意位置，进入目录后执行（需 root）
bash install.sh                 # 安装最新版核心
bash install.sh -v v1.14.8      # 或指定版本
bash install.sh --tarball /path/to/sing-box-1.14.8-linux-amd64-glibc.tar.gz  # 或离线包

# 2. 验证
sb version
sb check                        # 配置校验，空配置也应为通过
systemctl status sing-box --no-pager

# 3. 添加第一个入站（示例），然后取客户端链接
sb add reality 443 auto www.microsoft.com
sb url reality-443
```

安装器检测到 `python3` 时会**复制** Web 文件到 `/etc/sing-box/web/`，但不生成密码、不启动监听。
只用 CLI 时无需执行第 3.2 节任何命令，面板不会运行。

### 3.2 Web 面板版（在 CLI 版基础上）

```bash
# 前置：install.sh 已执行成功，且服务器有 python3

# 1. 初始化密码（交互式，至少 12 位，两次输入）
sb web setup
#   生成 /etc/sing-box/web.json，权限 600

# 2. 启动面板（前台运行，只监听 127.0.0.1:8090）
sb web start

# 3. 本机通过 SSH 隧道访问（在本地电脑执行，不是在 VPS 执行）
ssh -L 8090:127.0.0.1:8090 user@你的VPS
#   然后本地浏览器打开 http://127.0.0.1:8090
```

自定义端口：`python3 /etc/sing-box/web/setup.py -p 8091`，启动需对应 `python3 /etc/sing-box/web/server.py --port 8091`。
面板强制绑定 `127.0.0.1`，传 `--host 0.0.0.0` 会被忽略并打印警告（`web/server.py` 的 `main()`）。

长期后台运行可选 systemd 托管（示例，未在实机验证；`web.json` 为 600，需以 root 运行）：

```ini
[Unit]
Description=sb-web panel
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /etc/sing-box/web/server.py
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
```

```bash
# 写入 /etc/systemd/system/sb-web.service 后
systemctl daemon-reload && systemctl enable --now sb-web
```

### 3.3 两种安装方式：在线 / 离线

| 方式 | 命令 | 校验来源 |
|---|---|---|
| 在线 | `bash install.sh` | GitHub Releases API 的 `asset.digest`，SHA256 不符即拒绝安装 |
| 离线 | `bash install.sh --tarball <包路径>` | 仍需访问 GitHub API 取 digest；无网络时无法校验，会拒绝安装。本地文件名必须与 GitHub 资产名一致，例如 `sing-box-1.14.8-linux-amd64-glibc.tar.gz` |

升级（保留配置/证书/备份）：`bash install.sh --update`。

安装器行为：
1. 识别 OS/架构（amd64、arm64），安装 curl/openssl/tar/jq 缺失依赖。
2. 创建系统用户 `singbox`（nologin）。
3. 从 GitHub Releases API 读取资产 `digest` 作为 SHA256 基准，下载后强校验。
4. 二进制安装到 `/etc/sing-box/bin/sing-box`，设置 `cap_net_bind_service`。
5. 统一权限基线：根目录 750 `root:singbox`（服务账号可穿越），`config.json` 640 `root:singbox`，证书私钥 640，元数据/备份/脚本目录 700。
6. 写入 systemd unit 并启动。

## 4. 目录

```
/etc/sing-box/
  config.json      合并后的主配置（root:singbox 640，服务账号可读）
  inbounds/<tag>.json   每个入站独立片段
  meta/<tag>.json       客户端链接所需元数据
  certs/               自签证书（singbox 用户可读）
  backups/<时间戳>/    每次变更前快照
  bin/sing-box
  lib/*.sh
/usr/local/bin/sb
```

## 5. 使用

```bash
sb add reality 443 auto www.microsoft.com
sb add hy2     8443 auto example.com
sb add ss      8388 auto                       # 默认 2022-blake3-aes-128-gcm
sb add ss      8389 auto 2022-blake3-aes-256-gcm
sb add tuic    9443 auto example.com
sb add trojan  10443 auto example.com
sb add vmess   11443 auto example.com /ws
```

- 参数可选 `auto`：端口随机、UUID 自动生成、密码随机、路径随机。
- TLS 类协议（hy2/tuic/trojan/vmess）需域名或 IP；未指定时取本机出口 IP 并生成自签证书。
- 本机未配置可解析域名时，使用自签证书，客户端必须开启 `insecure` / `skip-cert-verify`。

管理：

```bash
sb info [name]                     # name 支持 tag / 协议 / 端口 / 协议-端口
sb url  [name]                     # 客户端链接
sb qr   [name]                     # 二维码（需 qrencode）
sb change <name> <opt> <值|auto>   # opt: port/id/pass/host/path/method；改 port 会同步重命名 tag/文件
sb del <name>                      # 需确认，自动备份
sb backups                         # 列出快照
sb rollback [id]                   # 回滚（默认最近一次）
sb status | log | check | start | stop | restart
sb bbr                             # 需确认
sb uninstall                       # 需输入 DELETE
```

危险操作可用 `--force` 跳过确认（自动化场景慎用）。

## 6. 安全边界与已知风险

| 风险 | 处理 | 残余 |
|---|---|---|
| 误删 | 删除确认 + 快照 + 回滚 | `--force` 跳过确认；使用者自行承担 |
| 配置语法错误 | check 通过才重启，失败回滚 | 语义错误（如 SNI 不可达）check 无法发现 |
| 私钥泄露 | meta 600，链接只含公钥/UUID | 拥有 root 者可读取全部；链接本身即凭证 |
| 自签证书 | 90 天 ECDSA P-256，单独 key | 客户端需 insecure，放弃证书身份验证 |
| 供应链投毒 | SHA256 对齐 GitHub API digest | 依赖 GitHub API 与 HTTPS 可信 |
| SS2022 无 TLS | 明确标注 insecure | 明文特征，仅限可信链路/内网测试 |
| 服务重启中断 | restart 而非热重载 | 切换瞬间连接断开 |

合规：sing-box 是 GPL 开源网络工具，本脚本仅做通用运维管理。使用者须在合法授权的网络与服务器上使用，遵守所在地法律法规。

## 7. 测试结果

`tests/test.sh` 当前 **37 项**，沙箱不触碰真实 `/etc`，但 `sing-box check` 优先使用真实核心（Windows：`tests/core/sing-box-1.14.8-windows-amd64/sing-box.exe`；Linux：`tests/core/sing-box-1.14.8-linux-amd64/sing-box`）。覆盖：

- 六协议 add、info、url 生成
- config.json 结构校验
- REALITY 私钥不出现在客户端链接
- change port → check → del --force → rollback 全链路
- 非法端口、路径穿越、未知协议、非法 UUID / SS 密钥均被拒绝
- 备份轮转、method 变更换密钥、change 字段协议匹配、非阻塞 logs、权限基线

运行：`cd tests && bash test.sh`。Windows 使用随附 `jq.exe`；Linux 使用系统 `jq`。`systemctl`/`journalctl`/`ss` 在测试中被 shim，不会操作真实服务。

CLI 提供数字快捷键：安装器在 `/usr/local/bin/` 建立 `1`–`29` 指向 `sb` 的符号链接，**直接敲数字即可调用，无需输入 `sb`**——`3` 等价于 `add ss`、`8 ss-443` 等价于 `url ss-443`；加前缀 `sb 3` 同样有效。`sb`（无参数）在交互终端显示**可选择的管理菜单**（输入编号执行、回车退出；管道/Cron 下回退打印帮助，不会卡住），`27` 显示编号表；7/8/9/11 不带 name 时列出配置供选择。数字仅是命令别名，确认/备份/check/回滚逻辑与全称命令完全一致。帮助菜单在交互式终端以双色显示（标题亮绿、正文浅绿；管道/测试捕获时为纯文本）。卸载会一并清理链接。

参考 233boy 脚本新增四项（见 `COMPARISON.md`）：
- **模糊匹配**：`info VMESS`、`8 443` 等关键词匹配；先精确后模糊，多命中列候选让你选。
- **`gen` 干跑**（编号 28）：`sb gen ss 443 auto` 只打印 `{"inbound":..., "meta":...}`，不落盘、不备份、不重启。
- **`bin` 白名单透传**（编号 29）：`sb bin check|format|generate|geoip|geosite|merge|rule-set|tools`；**明确禁止 `run`**，防止绕过 systemd 与降权加固。

Web API 测试：`cd web && python3 test_web.py` → **34/34** 通过。

## 8. Web 面板（sb-web）

交付：`web/server.py`（Python 标准库，零第三方依赖）、`web/index.html`（单文件前端）、`web/setup.py`（初始化）。

| 设计项 | 实现 | 收益 / 代价 |
|---|---|---|
| 后端 | 纯 HTTP 调用现有 `sb` CLI | 安全逻辑零重复实现；每次操作多约 50ms 进程开销 |
| 监听 | 强制 `127.0.0.1` | 不暴露公网；远程访问需 SSH 隧道 `-L 8090:127.0.0.1:8090` |
| 认证 | PBKDF2 20 万次 + 服务端会话 + HttpOnly/SameSite Cookie + 失败 5 次锁定 300s | 密码不上明文存储；会话可过期 |
| 命令安全 | `subprocess.run([...])` 参数数组，命令白名单 + 参数正则校验 | 无 shell 拼接，注入被拒 |
| 写操作 | 前端弹窗 + 后端确认令牌（绑定具体动作与参数） | 双端二次确认，`--force` 仅后端在确认后使用 |
| 审计 | 每次动作写入 `/var/log/sb-web-audit.log` | 可追溯；需日志轮转（logrotate） |
| 功能 | 只读：status/check/list/url/qr/info/log/backups；写：add/del/change；`/api/qr.png` 输出二维码图片 | 不含服务控制/BBR/更新 |

安装、初始化密码与启动见「3.2 Web 面板版」。

Web 测试：`cd web && python3 test_web.py` → 34/34 通过（认证、白名单、注入、路径穿越、确认令牌、审计脱敏、绑定地址、change 路由、二维码接口鉴权与 PNG 输出）。

**前端改版（精密控制台风格）**：`web/index.html` 为单文件、零依赖的响应式界面——左侧固定导航、四格概览条、协议彩色标签、空状态引导、终端风格输出区，支持深色/浅色主题切换（记忆到 localStorage）。新增两项：

- **配置编辑**：列表每行「编辑」按钮 → 弹窗按协议显示可改字段（端口、UUID/ID、密码/密钥、加密方式、域名/SNI、WS 路径）；只提交变化的项，每项独立走 `sb change`（备份 → check → 重启），切换 SS 加密方式会自动换密钥、跳过同时提交旧密码。
- **二维码图片**：列表「二维码」按钮 → 弹窗显示由后端 `/api/qr.png?name=<tag>` 实时生成的 PNG（纯 Python 标准库实现 `web/qrcode.py`，不联网、不依赖 qrencode/第三方包），附「复制分享链接」。

安全逻辑（登录会话、确认令牌、二次确认、审计脱敏）保持不变；新增 `change` 路由同样需二次确认，密码值不写审计日志。已在真实 Chrome 完成端到端验证：登录 → 编辑弹窗 → 改端口 19460→19461 并保存 → 列表实时更新；二维码弹窗显示可扫描图片（并用 `zbarimg` 解码核对链接一致）。Web API 回归 34/34。测试密码见 `web/init_browser_test.py`（本地演示用，生产请 `sb web setup` 自行设置）。

## 9. 自查自纠记录

首轮 25 项测试后自查发现并修复 8 项：

| # | 缺陷 | 修复 |
|---|---|---|
| 1 | `check_domain` 直接 `die`，导致 IP 型 Reality SNI 无法通过 | 新增 `valid_host`（域名或 IP）与 `check_host` |
| 2 | `apply_change method` 不换密钥，128→256 必失败 | 变更时同步生成匹配长度的密钥 |
| 3 | `rollback` 内 `die` 直接 exit，外层 `|| true` 捕获不到 | 改为 `return 1`；回滚前再做一次快照 |
| 4 | 备份无上限，长期运行填满磁盘 | 轮转保留最近 20 份（`BACKUP_KEEP` 可配） |
| 5 | `rand_password` 删除 base64 字符导致熵下降 | 改为 `openssl rand -hex 24` |
| 6 | `valid_path` 黑名单正则可绕过 | 改白名单 `^/[A-Za-z0-9_./-]+$` 且禁 `..` |
| 7 | `install.sh` 参数双循环解析；unit 升级时源路径失效 | 合并解析循环；unit 源增加 `/etc/sing-box/systemd` 回退 |
| 8 | `ss` 添加忽略自定义密钥参数 | 支持合法 base64 密钥并校验 24/44 字符长度 |

回归：原 25 项 + 自查 7 项 = 32/32 通过（真实 sing-box 1.14.8 check）。自查期间自身引入一次 UUID 正则漏段，已被测试捕获并修复。

### 第二轮自查（CLI + Web 全量）

| # | 缺陷 | 影响 | 修复 |
|---|---|---|---|
| 1 | `/etc/sing-box` 为 root:root 700，配置 600 | **服务账号 singbox 无法穿越目录、无法读配置，systemd 启动必失败** | 新增统一 `harden_permissions`：目录 750 root:singbox、配置 640、私钥 640 |
| 2 | `rollback` 用 `chmod -R go-rwx` 覆盖全目录 | 任何回滚后再次破坏服务账号权限 | 改用同一权限基线入口 |
| 3 | `service_restart` 用 `die`，且事务未捕获 | 校验通过后重启失败不会回滚，服务起不来 | 改为返回 1，事务把"重启失败"纳入回滚 |
| 4 | `validate_config`/`rebuild_config` 内部 `die` | 直接 exit，绕过外层回滚 | 改为 stderr + return 1 |
| 5 | Web `log` 调 `sb log`（`journalctl -f`） | **接口 8 秒超时，日志页永远报错** | 新增非 follow 的 `sb logs [n]`，Web 改调它 |
| 6 | Web 确认令牌为确定性字符串 | 客户端可自行推导，未绑定会话 | 改服务端随机密钥 HMAC，绑定会话 token 与参数 |
| 7 | `change pass/id/path` 不校验协议 | 对 Reality/Trojan/Hy2 写出 check 必拒绝的字段 | 按协议限制可变更项 |
| 8 | 审计日志明文记录密码、按 umask 创建 | 其他本机用户可读密码 | 密码打码为 `***`，日志显式 0600 |
| 9 | 安装器把 `test_web.py` 部署到生产目录；离线包校验值未校验格式 | 污染部署；校验失败信息不清 | 跳过 `test_*`；校验值必须匹配 64 位 hex |
| 10 | Web `_host`/`list_configs` 与 CLI 不一致 | 非法主机绕过 Web 校验；配置路径不可移植 | 对齐主机正则；元数据目录从配置文件位置推导 |

回归：CLI 37/37（真实 sing-box 1.14.8 check）+ Web 23/23。

### 第三轮验证（WSL Ubuntu 24.04 真实 Linux）

在 WSL2 Ubuntu 24.04.5 上以 root 执行 `install.sh -v v1.14.8`：SHA256 校验通过，核心 1.14.8 安装，`singbox` 系统用户创建，`/etc/sing-box` 权限为 `750 root:singbox`，systemd 服务启动。真实 Linux 测试发现并修复 3 项：

| # | 缺陷 | 影响 | 修复 |
|---|---|---|---|
| 1 | `sb rollback --force` 仍提示输入备份 ID | 自动化/API 场景卡在 `read`，无法回滚 | `FORCE=1` 时跳过交互式输入 |
| 2 | systemd unit `RestrictAddressFamilies` 未包含 `AF_NETLINK` | sing-box 无法创建 netlink socket，服务反复重启 | 加入 `AF_NETLINK` |
| 3 | `tests/test.sh` 在 Linux 下硬用 `jq.exe`，且会调用真实 `systemctl` | 测试假失败并影响真实服务 | 跨系统选择 jq/核心；shim `systemctl`/`journalctl`/`ss` |

真实 Linux 回归：CLI 沙箱 37/37（真实 Linux 核心 check）+ Web 23/23；真实服务 `active`，以 `singbox` 用户运行；添加/删除 SS 443 后服务保持 active，确认非 root 可绑定低端口。

### 第四轮：对比 233boy 后的增强 + Web 编辑/二维码

对照 `COMPARISON.md` 落地四项高价值增强（交互菜单、模糊匹配、`gen`、`bin`），并修复用户反馈的 Web 两项缺失：

| # | 问题 / 需求 | 修复 |
|---|---|---|
| 1 | `sb` 无参数只打印帮助，需两步操作 | 交互菜单：TTY 下列编号+配置数、输编号执行、回车退出；非 TTY 回退帮助 |
| 2 | 名称必须精确匹配 | `meta_hits()` 先精确后大小写不敏感模糊；多命中列候选 |
| 3 | 预览生成结果只能先 add 再删 | `gen` 干跑：`DRY_RUN` 贯穿生成器/写文件/事务，只输出 JSON |
| 4 | 无法使用 sing-box 原生子命令 | `bin` 白名单透传，`run` 明确拒绝 |
| 5 | Web 不能编辑配置 | `change` 路由 + 前端按协议生成编辑表单，保留二次确认与审计脱敏 |
| 6 | Web「二维码」只输出文本、看不到图 | 纯标准库 QR 生成器 + `/api/qr.png`，弹窗展示图片，附复制链接 |

编写二维码生成器时发现并修复两个自身缺陷：数据列扫描用 `for range` 固定序列，在 `right==6→5` 后重复第 4 列；版本信息位把 6×3 块的行列写反（v7+ 解码失败）。修复后矩阵与参考实现逐格一致，`zbarimg` 解码通过。

第四轮回归：CLI **45/45**、Web **34/34**；真实 Chrome 验证编辑保存与二维码显示均通过。

## 10. 未完成的验证（诚实披露）

- 已在 WSL2 Ubuntu 24.04.5 真实 Linux 环境执行安装器与 systemd 启动；尚未在公网 VPS 上做长期稳定性、真实入站连通性与防火墙联动验证。
- Linux 安装包 SHA256 与 GitHub Releases API 记录一致：`3dfb6eb1b824596d72f4b6c567d061026a0d3fe035ab4bff34655c4cc247f3f9`；Windows 测试核心校验值为 `2d92eebbfe43cba7830eabac506309a97bf7ba6b2e8ba54543dc49baf3fb84f6`。
- `setcap` 安装未告警，systemd `AmbientCapabilities` 已通过非 root 绑定 443 实测；不同宿主机内核仍建议部署后执行 `sb check` 与 `sb status` 复核。
- 已在真实 Chrome 完成面板端到端验证（登录、主题切换、二维码图片、编辑并保存、列表刷新）；公网 VPS 上的浏览器/隧道访问仍需在部署环境复核。HTTP API 层覆盖 34 项自动测试。
- `web/qrcode.py` 生成的二维码已用 `zbarimg` 对短链与 v14 长链（约 350 字节 VMess URL）解码核对，与参考实现矩阵一致；版本上限 15（纠错级别 M），超长链接会明确报错。
- 面板审计日志无自动轮转，长期运行需配置 logrotate。
