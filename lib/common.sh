#!/usr/bin/env bash
# common.sh - 安全原语：日志、确认、原子写、备份、回滚、输入校验
# 依赖：coreutils, jq；所有函数禁止 eval 用户输入。

# ---------- 路径常量 ----------
SBDIR=/etc/sing-box
BIN=$SBDIR/bin/sing-box
CONF=$SBDIR/config.json
INDIR=$SBDIR/inbounds
MDIR=$SBDIR/meta
BDIR=$SBDIR/backups
CDIR=$SBDIR/certs
LDIR=$SBDIR/logs
TMPI=$SBDIR/.tmp
UNIT=/etc/systemd/system/sing-box.service
SERVICE=sing-box
RUN_USER=singbox

# ---------- 输出 ----------
log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARN : %s\n' "$*" >&2; }
ok()   { printf '  OK : %s\n' "$*"; }

# ---------- 权限基线 ----------
# 核心矛盾：systemd 以 RUN_USER 运行，必须能"穿越" $SBDIR 并读取 config.json
# 与证书；其余目录（元数据、备份、脚本）保持仅 root 可读写。
# 统一入口，避免 install / rebuild / rollback / ensure_cert 各写一套而互相破坏。
harden_permissions() {
  [[ -d $SBDIR ]] || return 0
  local u=${RUN_USER:-singbox} d f
  if id -u "$u" >/dev/null 2>&1; then
    chown -R "root:$u" "$SBDIR" 2>/dev/null || true
    [[ -f $CONF ]] && chown "root:$u" "$CONF" 2>/dev/null || true
    [[ -f $CONF ]] && chmod 640 "$CONF" 2>/dev/null || true
  else
    # 无系统用户时（如测试沙箱）退回纯 root 模式
    [[ -f $CONF ]] && chmod 600 "$CONF" 2>/dev/null || true
  fi
  chmod 750 "$SBDIR" 2>/dev/null || true
  [[ -d $SBDIR/bin ]] && chmod 755 "$SBDIR/bin" 2>/dev/null || true
  [[ -f $BIN ]] && chown root:root "$BIN" 2>/dev/null || true
  [[ -f $BIN ]] && chmod 755 "$BIN" 2>/dev/null || true
  for d in inbounds meta backups lib web .tmp; do
    [[ -d $SBDIR/$d ]] && chmod 700 "$SBDIR/$d" 2>/dev/null || true
  done
  for d in certs logs; do
    [[ -d $SBDIR/$d ]] && chmod 750 "$SBDIR/$d" 2>/dev/null || true
  done
  for f in "$SBDIR"/certs/*.key; do
    [[ -f $f ]] && chmod 640 "$f" 2>/dev/null || true
  done
  for f in "$SBDIR"/certs/*.crt; do
    [[ -f $f ]] && chmod 644 "$f" 2>/dev/null || true
  done
  for f in "$SBDIR"/inbounds/*.json "$SBDIR"/meta/*.json; do
    [[ -f $f ]] && chmod 600 "$f" 2>/dev/null || true
  done
  [[ -f $SBDIR/web.json ]] && chmod 600 "$SBDIR/web.json" 2>/dev/null || true
}

need_root() { [[ $EUID -eq 0 ]] || die "需要 root 权限（sudo -i 后执行）"; }
need_cmd()  { command -v "$1" >/dev/null 2>&1 || die "缺少依赖：$1"; }
have_cmd()  { command -v "$1" >/dev/null 2>&1; }

# ---------- 交互输入健壮性 ----------
# 全角数字（中文输入法常见）转半角。用纯字符串替换，与 locale 无关
# （tr 在非 UTF-8 locale 下按字节处理，会把全角数字转成乱码，故不用 tr）。
_normalize_digits() {
  local s=${1-}
  s=${s//０/0}; s=${s//１/1}; s=${s//２/2}; s=${s//３/3}; s=${s//４/4}
  s=${s//５/5}; s=${s//６/6}; s=${s//７/7}; s=${s//８/8}; s=${s//９/9}
  printf '%s' "$s"
}
# 去前导零，避免 bash 算术把 "08"/"09" 当八进制而报 "value too great for base"。
# 空串保持空（菜单靠空输入退出），单个 0 保留。
_strip_leading_zero() {
  local s=${1-}
  [[ -z $s ]] && return 0
  s="${s#"${s%%[!0]*}"}"
  [[ -z $s ]] && s=0
  printf '%s' "$s"
}
# 交互式读取一行。TTY 下启用 readline 行编辑（-e）：退格/DEL 改字、↑↓ 历史、
# Home/End 均正常；非 TTY（Web/Cron/管道）退化为普通 read -r，不产生转义码、不阻塞。
# 用法：read_input 变量名 [提示语]
read_input() {
  local __ri_var=$1 __ri_prompt=${2-} __ri_line=
  [[ -n $__ri_prompt ]] && printf '%s' "$__ri_prompt" >&2
  if [[ -t 0 ]]; then
    IFS= read -r -e __ri_line || return 1
  else
    IFS= read -r __ri_line || return 1
  fi
  printf -v "$__ri_var" '%s' "$__ri_line"
}
# 读取编号/数字输入：在 read_input 基础上做全角→半角、去首尾空白、去前导零。
# 用法：read_index 变量名 [提示语]
read_index() {
  local __rx_var=$1 __rx_prompt=${2-} __rx_s=
  read_input __rx_s "$__rx_prompt" || return 1
  __rx_s=$(_normalize_digits "$__rx_s")
  __rx_s="${__rx_s#"${__rx_s%%[![:space:]]*}"}"
  __rx_s="${__rx_s%"${__rx_s##*[![:space:]]}"}"
  __rx_s=$(_strip_leading_zero "$__rx_s")
  printf -v "$__rx_var" '%s' "$__rx_s"
}

# ---------- 确认：默认拒绝 ----------
# 用法：confirm "删除配置 X?" || return 1
confirm() {
  local prompt=${1:-"确认继续？"} ans
  [[ ${FORCE:-0} == 1 ]] && { warn "已通过 --force 跳过确认"; return 0; }
  [[ ! -t 0 ]] && die "非交互环境且未指定 --force，拒绝执行危险操作"
  printf '%s [y/N]: ' "$prompt" >&2
  read_input ans || return 1
  case $ans in [yY]|[yY][eE][sS]) return 0;; *) return 1;; esac
}

# ---------- 原子写：先写临时文件，校验后 mv ----------
atomic_write() {
  local dst=$1 mode=${2:-600} tmp
  mkdir -p "$(dirname "$dst")"
  tmp=$(mktemp "$TMPI/aw.XXXXXX") || die "mktemp 失败"
  cat > "$tmp" || { rm -f "$tmp"; die "写入失败：$dst"; }
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$dst" || { rm -f "$tmp"; die "替换失败：$dst"; }
}

# ---------- 输入校验 ----------
valid_port()  { [[ $1 =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_uuid()  { [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; }
valid_tag()   { [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; }
# 修复（审查 BUG-14）：原正则只约束整串首尾，"a-.b" 这类 label 以连字符结尾的
# 写法能通过，但 DNS 会拒绝，导致后续证书/握手报难以排查的错。改为按 label
# 逐段校验：每段以字母数字开头和结尾，中间可含连字符，长度 <=63。
valid_domain(){
  local s=$1 label
  [[ $s =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
  (( ${#s} <= 253 )) || return 1
  local IFS=.
  for label in $s; do
    [[ $label =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
  done
}
valid_ipv4()  { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && local o && for o in ${1//./ }; do ((o<=255)) || return 1; done; }
# 修复（审查 P2-5）：IPv6 字面量校验——只许十六进制组与冒号，:: 最多一次，
# 组数不超过 8；拒绝任何注入字符（进证书 CN / 文件名 / URL 前的安全底线）。
valid_ipv6()  {
  local s=$1
  [[ $s == *:* ]] || return 1
  [[ $s != *:::* ]] || return 1                       # 禁止 3 个以上连续冒号
  # 修复（审查 BUG-08）：原判断 ${s//::/::} 恒等于原串使 || 恒真，":: 最多一次"
  # 形同虚设，1::2::3 被错误放行。改为计数式：:: 出现次数 <= 1。
  # 同时支持 IPv4-mapped 写法 ::ffff:1.2.3.4（尾段是点分 IPv4）。
  local tail=${s##*:}
  if [[ $tail == *.* ]]; then
    # IPv4-mapped/嵌入写法（::ffff:1.2.3.4）：把尾部 IPv4 换成两个十六进制组
    # 再走标准校验。1.2.3.4 -> 102:304，组数按标准 IPv6 计。
    valid_ipv4 "$tail" || return 1
    local o1 o2 o3 o4
    IFS=. read -r o1 o2 o3 o4 <<<"$tail"
    local hex; printf -v hex '%x:%x' "$((10#$o1*256+10#$o2))" "$((10#$o3*256+10#$o4))"
    s="${s%:*}:$hex"
  fi
  [[ $s =~ ^[0-9a-fA-F:]+$ ]] || return 1
  local dbl; dbl=$(grep -o '::' <<<"$s" | wc -l)
  (( dbl <= 1 )) || return 1
  local IFS=: part groups=0 empties=0
  for part in $s; do
    if [[ -z $part ]]; then (( empties++ )); else
      (( ${#part} <= 4 )) || return 1
      (( groups++ ))
    fi
  done
  if (( empties == 0 )); then (( groups == 8 )) || return 1
  else
    (( dbl == 1 )) || return 1
    (( groups <= 7 )) || return 1
  fi
}
valid_ip()    { valid_ipv4 "$1" || valid_ipv6 "$1"; }
# 路径白名单：只许字母数字、下划线、连字符、点、斜杠；且禁止 .. 段
valid_path()  { [[ $1 =~ ^/[A-Za-z0-9_./-]+$ && $1 != *..* ]]; }
valid_b64()   { [[ $1 =~ ^[A-Za-z0-9+/]+={0,2}$ ]]; }
valid_host()  { valid_domain "$1" || valid_ip "$1"; }

check_uuid()  { valid_uuid "$1"  || die "UUID 非法：'$1'"; }
check_port()  { valid_port "$1"  || die "端口非法：'$1'（范围 1-65535）"; }
check_tag()   { valid_tag "$1"    || die "名称非法：'$1'（小写字母/数字/连字符，1-32 位）"; }
check_domain(){ valid_domain "$1" || die "域名非法：'$1'"; }
check_host()  { valid_host "$1"  || die "域名/IP 非法：'$1'"; }
check_path()  { valid_path "$1"  || die "路径非法：'$1'（只许 [A-Za-z0-9_./-] 且不含 ..）"; }

# 端口是否被系统其它进程占用（TCP 或 UDP 任一协议被占即冲突）。
# 返回 0=占用。现代化为协议感知：ss 分别检查 tcp/udp，避免 UDP-only 端口漏检。
port_in_use() {
  local p=$1
  if have_cmd ss; then
    ss -H -lntu 2>/dev/null | awk -v p="$p" '$4 ~ ":"p"$" {found=1} END{exit !found}' && return 0
  fi
  if have_cmd lsof; then
    lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    lsof -nP -iUDP:"$p" >/dev/null 2>&1 && return 0
  fi
  return 1
}

# 端口是否已被本工具自己的另一个配置占用（跨协议唯一）。
# 排除 exclude_tag：change 改端口时允许沿用自身旧端口。
# 返回 0=冲突，并回显占用者 tag。
port_in_meta() {
  local p=$1 exclude=${2:-} fm fp ftag
  for fm in "$MDIR"/*.json; do
    [[ -f $fm ]] || continue
    ftag=$(basename "$fm" .json)
    [[ $ftag == "$exclude" ]] && continue
    fp=$(jq -r '.port // ""' "$fm" 2>/dev/null | tr -d '\r')
    [[ $fp == "$p" ]] && { printf '%s' "$ftag"; return 0; }
  done
  return 1
}

# 变更放行前的统一端口冲突检查：系统占用 + 自身 meta 重复。
# 成功返回 0；冲突时 die 并说明占用者（die 在 with_transaction 外调用，零副作用）。
check_port_available() {
  local p=$1 exclude=${2:-} owner
  if owner=$(port_in_meta "$p" "$exclude"); then
    die "端口 $p 已被配置 $owner 占用（跨协议端口必须唯一）"
  fi
  if port_in_use "$p"; then
    die "端口 $p 已被系统其它进程占用（请先停掉该进程或换端口）"
  fi
  return 0
}

# 重启后健康复核：等待服务进入 active 状态。
# TCP/UDP 监听复核由 service_restart 调用 wait_ports_listening 完成。
service_active() {
  systemctl is-active --quiet "$SERVICE" 2>/dev/null
}

# 等待指定端口进入监听态（最多 wait 秒，每 0.4s 轮询一次）。
# 无 ss/lsof 时跳过（不因缺少工具而误判失败）。
wait_ports_listening() {
  local ports=("$@") i t=0 have_tool=0 f
  # 自检：ss 必须能给出可用的监听输出（测试 shim / 无权限环境 ss 无 stdout），
  # 否则跳过复核，避免把"探测不到"误判成"端口未监听"。
  local use_ss=0
  if have_cmd ss; then
    local probe; probe=$(ss -H -lntu 2>/dev/null | head -1)
    [[ -n $probe ]] && { have_tool=1; use_ss=1; }
  fi
  have_cmd lsof && have_tool=1
  (( have_tool == 0 )) && return 0
  while (( t < 15 )); do
    local all=1
    for f in "${ports[@]}"; do
      [[ -n $f ]] || continue
      if (( use_ss )); then
        ss -H -lntu 2>/dev/null | awk -v p="$f" '$4 ~ ":"p"$" {found=1} END{exit !found}' || all=0
      else
        lsof -nP -iTCP:"$f" -sTCP:LISTEN >/dev/null 2>&1 || \
          lsof -nP -iUDP:"$f" >/dev/null 2>&1 || all=0
      fi
    done
    (( all == 1 )) && return 0
    sleep 0.4
    t=$((t+1))
  done
  return 1
}

# 收集当前 meta 中所有端口（用于重启后监听复核）
all_configured_ports() {
  local fm
  for fm in "$MDIR"/*.json; do
    [[ -f $fm ]] || continue
    jq -r '.port // empty' "$fm" 2>/dev/null
  done
}

rand_port() {
  local p tries=0 r
  while (( tries < 50 )); do
    # 修复（审查 P3）：bash RANDOM 上限 32767，取模后永远到不了 33792~65523。
    # SRANDOM 为 32 位（bash>=5.0）；老版本回退到两次 RANDOM 拼 30 位。
    if [[ -n ${SRANDOM+x} ]]; then r=$SRANDOM
    else r=$(( (RANDOM << 15) ^ RANDOM )); fi
    p=$(( (r % 64500) + 1024 ))
    port_in_use "$p" || { printf '%s' "$p"; return 0; }
    (( ++tries ))
  done
  die "无法找到空闲端口"
}

rand_password() { openssl rand -hex 24; }
rand_b64()      { openssl rand -base64 "$1" | tr -d '\n'; }
rand_hex()      { openssl rand -hex "$1"; }
new_uuid()      { "$BIN" generate uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid; }

# ---------- 备份 / 回滚 ----------
backup_create() {
  local reason=${1:-manual} id dst
  # 修复（审查 BUG-17）：原 ID 仅 4 位十六进制（65536 种），同秒并发可碰撞且
  # mkdir -p 不报错，两路备份写进同一目录互相覆盖。改用 mktemp -d 原子创建，
  # 6 位随机后缀由 mktemp 保证同目录内唯一（X 越多熵越高）。
  local ts; ts="$(date '+%Y%m%d-%H%M%S')"
  dst=$(mktemp -d "$BDIR/$ts.XXXXXX") || die "创建备份目录失败"
  id=$(basename "$dst")
  [[ -f $CONF ]] && cp -p "$CONF" "$dst/config.json"
  [[ -d $INDIR ]] && cp -rp "$INDIR" "$dst/inbounds"
  [[ -d $MDIR ]] && cp -rp "$MDIR" "$dst/meta"
  printf '%s' "$reason" > "$dst/.reason"
  chmod -R go-rwx "$dst"
  printf '%s' "$id" > "$SBDIR/.last_backup"
  chmod 600 "$SBDIR/.last_backup"
  # 轮转：最多保留 20 份，按目录名（时间戳开头）升序淘汰最旧
  local keep=${BACKUP_KEEP:-20} arr=() i=0
  # 同时匹配新格式（时间戳.后缀）与旧格式（时间戳-后缀）
  for d in "$BDIR"/[0-9]*; do
    [[ -d $d ]] && arr+=("$d")
  done
  if ((${#arr[@]} > keep)); then
    for d in "${arr[@]}"; do
      i=$((i+1))
      if ((i <= ${#arr[@]} - keep)); then rm -rf "$d"; fi
    done
  fi
  printf '%s' "$id"
}

backup_list() {
  local d
  for d in "$BDIR"/*; do
    [[ -d $d ]] || continue
    printf '%-24s  %s\n' "$(basename "$d")" "$(cat "$d/.reason" 2>/dev/null || echo unknown)"
  done
}

rollback() {
  local id=${1:-} src
  local depth=${2:-0}
  # 防止自递归失控：回滚失败会再建一个 pre-rollback 快照并递归，
  # 若底层故障持续存在（磁盘满/核心损坏）会无限创建备份、栈溢出。
  # 只允许自重试一次（depth 0 -> 1），第二次失败直接如实报错。
  if (( depth > 1 )); then
    printf 'ERROR: 回滚重试次数超限，停止以避免无限递归\n' >&2
    return 1
  fi
  if [[ -z $id ]]; then
    [[ -f $SBDIR/.last_backup ]] || die "没有可回滚的备份"
    id=$(cat "$SBDIR/.last_backup")
  fi
  # 兼容新旧两种 ID：新 mktemp 格式 YYYYmmdd-HHMMSS.XXXXXX，旧格式 YYYYmmdd-HHMMSS-xxxx
  [[ $id =~ ^[0-9]{8}-[0-9]{6}\.[A-Za-z0-9]{6}$ || $id =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$ ]] \
    || { printf 'ERROR: 备份 ID 非法：%s\n' "$id" >&2; return 1; }
  src="$BDIR/$id"
  [[ -d $src ]] || { printf 'ERROR: 备份不存在：%s\n' "$id" >&2; return 1; }
  [[ -d $src/inbounds && -d $src/meta ]] || { printf 'ERROR: 备份不完整：%s\n' "$id" >&2; return 1; }
  log "回滚到备份 $id"
  # 回滚本身也做快照，避免回滚到错误备份后完全丢失当前状态
  local self_bid; self_bid=$(backup_create "pre-rollback-$id")
  rm -rf "$INDIR" "$MDIR"
  mkdir -p "$INDIR" "$MDIR"
  cp -rp "$src/inbounds"/. "$INDIR/"
  cp -rp "$src/meta"/. "$MDIR/"
  [[ -f $src/config.json ]] && cp -p "$src/config.json" "$CONF"
  harden_permissions
  local next=$((depth + 1))
  if ! rebuild_config; then
    printf 'ERROR: 回滚后配置合并失败，尝试恢复到回滚前状态\n' >&2
    rollback "$self_bid" "$next" >/dev/null 2>&1 || true
    return 1
  fi
  if ! validate_config; then
    printf 'ERROR: 回滚后配置校验失败，尝试恢复到回滚前状态\n' >&2
    rollback "$self_bid" "$next" >/dev/null 2>&1 || true
    return 1
  fi
  if ! service_restart; then
    printf 'ERROR: 回滚配置已恢复，但服务重启失败，请人工检查\n' >&2
    return 1
  fi
  ok "已回滚到 $id（回滚前状态已保存为 $self_bid）"
}

# ---------- 配置校验 ----------
validate_config() {
  # 不使用 die：调用方需要在校验失败时执行回滚，die 会直接退出进程
  if [[ ! -x $BIN ]]; then
    printf 'ERROR: 找不到 sing-box 核心：%s\n' "$BIN" >&2
    return 1
  fi
  local err; err=$("$BIN" check -c "$CONF" 2>&1) || {
    warn "sing-box check: $err"
    return 1
  }
  return 0
}

# ---------- 名称解析：支持 tag / 协议名 / 端口 / 协议-端口 ----------
meta_matches() {
  local f=$1 k=$2 p port tag
  p=$(jq -r '.protocol // ""' "$f" | tr -d '\r')
  port=$(jq -r '.port|tostring' "$f" | tr -d '\r')
  tag=$(basename "$f" .json)
  [[ $tag == "$k" || $p == "$k" || $port == "$k" || "$p-$port" == "$k" ]]
}

# 模糊匹配：仅在精确匹配无结果时使用；大小写不敏感的子串匹配。
# 引号包住 $kl 保证用户输入里的 * ? [ ] 不被当成通配符。
meta_matches_fuzzy() {
  local f=$1 k=$2 kl=${2,,} p port tag
  p=$(jq -r '.protocol // ""' "$f" | tr -d '\r' | tr '[:upper:]' '[:lower:]')
  port=$(jq -r '.port|tostring' "$f" | tr -d '\r')
  tag=$(basename "$f" .json | tr '[:upper:]' '[:lower:]')
  [[ $tag == *"$kl"* || $p == *"$kl"* || $port == *"$kl"* ]]
}

meta_hits() {
  local key=${1:-} f pass matched
  HITS=()
  if [[ -z $key ]]; then
    for f in "$MDIR"/*.json; do [[ -f $f ]] && HITS+=("$f"); done
    ((${#HITS[@]})) && return 0
    return 1
  fi
  # 先精确、后模糊；一旦某一轮命中就停止，避免精确结果被模糊结果淹没
  for pass in exact fuzzy; do
    for f in "$MDIR"/*.json; do
      [[ -f $f ]] || continue
      if [[ $pass == exact ]]; then
        meta_matches "$f" "$key" && HITS+=("$f")
      else
        meta_matches_fuzzy "$f" "$key" && HITS+=("$f")
      fi
    done
    ((${#HITS[@]})) && return 0
  done
  return 1
}

resolve_meta() {
  local key=$1
  meta_hits "$key" || return 1
  printf '%s' "${HITS[0]}"
}

pick_meta() {
  local key=${1:-}
  meta_hits "$key" || { printf 'ERROR: 未匹配到配置：%s\n' "${key:-all}" >&2; return 1; }
  local hits=("${HITS[@]}")
  if ((${#hits[@]} == 1)); then printf '%s' "${hits[0]}"; return 0; fi
  printf '匹配到 %d 个配置：\n' "${#hits[@]}" >&2
  local i=1
  for f in "${hits[@]}"; do
    printf '  %d) %-20s %s\n' "$i" "$(basename "$f" .json)" "$(jq -r '[.protocol, (.port|tostring)]|join(":")' "$f")" >&2
    ((i++))
  done
  local n
  printf '选择序号 [q 取消]: ' >&2
  # 修复（审查 P3）：非交互 stdin（如 /dev/null）read 失败时给出明确提示，
  # 而非静默返回 1。仍保留管道传入序号的能力（测试与脚本化场景依赖）。
  if ! read -r n; then
    printf 'ERROR: 无法读取序号，请指定具体名称（如 sb info <tag>）\n' >&2
    return 1
  fi
  [[ $n == [qQ] ]] && return 1
  if [[ ! $n =~ ^[0-9]+$ ]] || ((n<1 || n>${#hits[@]})); then
    printf 'ERROR: 无效序号\n' >&2; return 1
  fi
  printf '%s' "${hits[n-1]}"
}
