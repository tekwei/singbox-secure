# 与 233boy/sing-box 对比分析及增强建议

对比时间：2026-12-10。来源：
- 安装脚本 `https://github.com/233boy/sing-box/raw/main/install.sh`（461 行，静态阅读，未执行）
- 文档 `https://233boy.com/sing-box/sing-box-script/`
- 本方案 `D:\workbuddy\singbox-secure\`

## 1. 结论先行

233boy 的强项是**协议覆盖广（20+）、命令简洁（sb 别名 + 模糊匹配 + 快捷选项）、安装极快、兼容 sing-box 原生命令**；本方案的强项是**安全（删除确认、变更回滚、降权运行、SHA256 校验）与 Web 面板**。

本次对比识别出 **4 项高价值增强**、**4 项可选增强**、**3 项不建议采纳**。下面逐项给出依据与落地方式，不改动现有安全逻辑。

---

## 2. 高价值增强建议（建议做）

### 2.1 交互式裸命令菜单（sb 无参数时）

- **参考点**：233boy 安装后输入 `sb` 会显示交互式管理菜单，回车退出，零学习成本。
- **本方案现状**：`sb` 无参数是打印帮助文本后退出。我们已做数字快捷键，但仍是"看帮助 → 再输数字"两步。
- **建议**：把 `sb` 无参数做成交互式菜单——列出编号 + 当前配置数量，读一个数字执行对应命令，空回车退出。数字直调（`3`、`8 ss-443`）保持不变。
- **收益**：新手体验大幅提升；与"数字直调"一脉相承，不引入新机制。
- **代价**：需处理非交互场景（管道/Cron）——检测到 stdin 非 TTY 时回退到打印帮助，避免卡住。

### 2.2 模糊配置匹配（[name] 关键词）

- **参考点**：233boy 的 `sb info tcp` / `sb del REALITY` 用关键词匹配配置；唯一命中自动选择，多命中列出候选要求选择。
- **本方案现状**：`pick_meta` 支持 tag / 协议 / 端口 / 协议-端口，但需查证"多命中时是否给出候选选择"。
- **建议**：确认并补齐——多命中时打印候选列表 + 编号让用户选；唯一命中直接操作。这与我们给数字直调做的 `prompt_name` 是同一模式，可复用。
- **收益**：配置多了之后不用记完整 tag，`8 ss`、`11 443` 都能用。

### 2.3 `gen` 干跑命令（只输出 JSON，不落盘）

- **参考点**：233boy 的 `sb gen <protocol>` 返回生成的 JSON 但不创建配置，供测试。
- **本方案现状**：无。要预览一个协议的生成结果只能真的 add 再删。
- **建议**：增加 `gen` 命令，复用 `protocols.sh` 的生成器，只打印 JSON，不调用 `with_transaction`、不重启服务。
- **收益**：安全（不影响运行配置）、便于调试和文档示例；实现成本低（生成器已存在）。

### 2.4 `bin` 原生命令透传

- **参考点**：233boy 的 `sb bin <args>` 直接调用 sing-box 核心的 `check/completion/format/generate/geoip/geosite/merge/rule-set/run/tools`。
- **本方案现状**：只有封装好的 `sb check`。
- **建议**：增加受限白名单的 `bin` 子命令，仅放行只读/生成类原生子命令（`check/format/generate/geoip/geosite/merge/rule-set/tools`），**禁止 `run`**（会绕过 systemd 与安全加固）。
- **收益**：进阶用户可用核心全部能力；白名单保证不破坏"非 root、systemd 托管"的安全边界。

---

## 3. 可选增强（按需）

### 3.1 更多协议（VLESS-TLS 族、AnyTLS、Socks、VMess-TCP/HTTP/QUIC）

- **参考点**：233boy 支持 20+ 协议。
- **本方案现状**：刻意收缩到 6 项（安全优先）。
- **建议**：若确有需求，优先补 `VLESS-WS/H2-HTTPUpgrade-TLS` 与 `AnyTLS`（较常用）；每加一个协议必须配套：生成器单元测试、真实核心 `check` 通过、客户端链接生成验证。不建议为"凑数"扩张——协议越多，配置组合与校验负担越大，与项目定位冲突。

### 3.2 `log <level>` 日志级别控制与 `log del`

- **参考点**：233boy 可设日志级别、删除日志，避免日志占满磁盘。
- **本方案现状**：`sb logs [n]` 只读，`sb log` 实时跟随；无级别控制、无日志清理。
- **建议**：增加 `log level <level>`（改 config.json 的 log.level，走 `with_transaction`）与 `log clean`（截断日志）。注意与现有 `log`/`logs` 命令区分，避免语义冲突。

### 3.3 `reinstall` 与更细的 `update`

- **参考点**：233boy 有 `sb reinstall`、`sb update [core|sh|caddy] [ver]`。
- **本方案现状**：`sb update` 调 `install.sh --update`（核心+脚本一起）；无 reinstall 细分。
- **建议**：把 `update` 拆成 `update core` / `update sh` / `update all`，并加 `reinstall`（保留配置重装）。实现前需确认 `install.sh --update` 是否已支持选择性更新，避免重复造轮子。

### 3.4 安装器增强（代理、NTP、多包管理器、OpenRC）

- **参考点**：233boy 安装器支持 `-p 代理`、`timedatectl set-ntp true`、apt/yum/zypper/apk、systemd/OpenRC。
- **本方案现状**：专注 apt/yum 系 + systemd + amd64/arm64；不支持代理参数、NTP 校准、OpenRC、Alpine。
- **建议**：
  - **代理参数** `-p/--proxy`：价值高（国内 VPS 访问 GitHub 常需代理），实现简单（下载前导出 `https_proxy`）。
  - **NTP 校准**：价值中（证书/时间敏感），可用 `timedatectl set-ntp true` 尽力而为，失败仅警告。
  - **OpenRC/Alpine**：价值低（会引入 glibc/gcompat 兼容问题），除非明确目标用户，否则不建议。

---

## 4. 不建议采纳（与定位冲突或引入风险）

| 项 | 原因 |
|---|---|
| `ddel` 批量删除 | 无确认批量删除正是本方案要消除的风险；若要支持，必须逐条确认 + 整体备份 + 可回滚，等价于把 `del` 循环调用，无独立价值 |
| `import` 导入 233boy 配置 | 强耦合对方脚本的内部格式，对方改版即失效；维护成本高、收益窄 |
| TLS 自动反代伪装网站（Caddy） | 引入额外服务与证书管理面，显著扩大攻击面，与本方案"最小依赖"定位冲突 |
| `wget --no-check-certificate` | 233boy 下载时关闭证书校验，直接破坏本方案最看重的供应链安全（SHA256 + HTTPS）。绝不能采纳 |

---

## 5. 落地状态（2026-12-10 更新）

第 2 节四项高价值增强**已全部实现并回归通过**：

- 2.1 交互菜单：`sb` 无参数且 stdin 为 TTY 时进入编号菜单，回车退出；非 TTY 回退帮助。
- 2.2 模糊匹配：`meta_hits()` 先精确后大小写不敏感子串，多命中列候选。
- 2.3 `gen` 干跑：`DRY_RUN` 贯穿生成器/写文件/事务，只输出 `{"inbound":..., "meta":...}`。
- 2.4 `bin` 白名单透传：放行 check/format/generate/geoip/geosite/merge/rule-set/tools，**禁止 run**。

同时按用户反馈补齐 Web 面板的**配置编辑**与**二维码图片显示**；回归 CLI 45/45、Web 34/34，真实 Chrome 端到端验证通过。第 3 节可选增强与第 4 节不建议项维持原判断，未采纳。

## 6. 一句话总结

高价值四项已落地；协议扩张和 OpenRC 支持留给明确需求时再做。
