#!/usr/bin/env bash
# test.sh - 沙箱自测：不触碰真实 /etc，覆盖六协议 add/info/url/change/del/rollback
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
SBX="$HERE/sandbox"

# 跨平台：优先用随仓库的 Windows jq.exe，否则用系统 jq
case $(uname -s) in
  MINGW*|MSYS*|CYGWIN*) JQ="$HERE/jq.exe" ;;
  *) JQ=$(command -v jq || true) ;;
esac
[[ -n $JQ ]] || { printf 'ERROR: 找不到 jq\n' >&2; exit 1; }

# 跨平台核心：Windows 用 sing-box.exe，Linux 用 sing-box
case $(uname -s) in
  MINGW*|MSYS*|CYGWIN*) CORE_BIN=$(find "$HERE/core" -type f -name 'sing-box.exe' 2>/dev/null | head -1) ;;
  *) CORE_BIN=$(find "$HERE/core" -type f -name 'sing-box' -perm -u+x 2>/dev/null | head -1) ;;
esac

rm -rf "$SBX"
mkdir -p "$SBX"/{lib,bin,shim,inbounds,meta,backups,certs,logs,.tmp}
for f in "$ROOT"/lib/*.sh; do
  sed "s|/etc/sing-box|$SBX|g" "$f" > "$SBX/lib/$(basename "$f")"
done
cp "$ROOT/sb" "$SBX/sb.real"

# 路径重定向 + 绕过 root 检查（仅测试副本）
sed -e "s|/etc/sing-box|$SBX|g" \
    -e 's|^need_root$|need_root(){ :; }|' \
    "$SBX/sb.real" > "$SBX/sb"
chmod +x "$SBX/sb"
rm -f "$SBX/sb.real"

# shim：curl 返回固定 IP，避开外网
cat > "$SBX/shim/curl" <<'EOF'
#!/usr/bin/env bash
printf '203.0.113.10'
EOF
chmod +x "$SBX/shim/curl"

# shim：沙箱测试不得触碰真实 systemd / 日志 / 端口状态
cat > "$SBX/shim/systemctl" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  is-enabled) exit 0 ;;
  is-active) echo active; exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat > "$SBX/shim/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "shim journalctl: $*" >&2
EOF
cat > "$SBX/shim/ss" <<'EOF'
#!/usr/bin/env bash
echo "shim ss: $*" >&2
EOF
chmod +x "$SBX/shim/systemctl" "$SBX/shim/journalctl" "$SBX/shim/ss"

# 模拟 sing-box 核心：check 用真实核心（若存在）否则用 jq 校验
cat > "$SBX/bin/sing-box" <<EOF
#!/usr/bin/env bash
case "\$1" in
  version) echo "sing-box 1.14.8 (test shim)" ;;
  generate)
    case "\$2" in
      uuid) echo "11111111-2222-4333-8444-555555555555" ;;
      reality-keypair)
        R="$CORE_BIN"
        if [[ -n \$R ]]; then
          KP=\$("\$R" generate reality-keypair 2>/dev/null)
          PRIV=\$(printf '%s\n' "\$KP" | awk -F': *' '/Private/{print \$2; exit}')
          PUB=\$(printf '%s\n' "\$KP" | awk -F': *' '/Public/{print \$2; exit}')
          printf '{"private_key":"%s","public_key":"%s"}\n' "\$PRIV" "\$PUB"
        else
          printf '{"private_key":"AAAAtestpriv","public_key":"AAAAtestpub"}\n'
        fi ;;
    esac ;;
  check)
    REAL="$CORE_BIN"
    if [[ -n \$REAL ]]; then
      exec "\$REAL" check -c "\$3"
    fi
    "$JQ" empty "\$3" >/dev/null 2>&1 ;;
  *) echo "shim: \$*" >&2 ;;
esac
EOF
chmod +x "$SBX/bin/sing-box"

export PATH="$SBX/shim:$HERE:$PATH"
pass=0; fail=0
run() {
  local name=$1; shift
  if "$@" >"$SBX/last.out" 2>&1; then
    printf 'PASS  %s\n' "$name"; ((pass++))
  else
    printf 'FAIL  %s\n' "$name"; sed 's/^/      /' "$SBX/last.out"; ((fail++))
  fi
}
show() { sed 's/^/      /' "$SBX/last.out" | head -8; }

printf '\n=== 1. 六协议添加 ===\n'
run "add reality"        "$SBX/sb" add reality 443 auto www.microsoft.com
run "add hy2"            "$SBX/sb" add hy2 8443 auto 203.0.113.10
run "add ss"             "$SBX/sb" add ss 8388 auto
run "add tuic"           "$SBX/sb" add tuic 9443 auto 203.0.113.10
run "add trojan"         "$SBX/sb" add trojan 10443 auto 203.0.113.10
run "add vmess"          "$SBX/sb" add vmess 11443 auto 203.0.113.10 /testws

printf '\n=== 2. 配置文件校验 ===\n'
n=$(ls "$SBX/inbounds"/*.json 2>/dev/null | wc -l)
[[ $n -eq 6 ]] && { printf 'PASS  6 个 inbound 片段\n'; ((pass++)); } || { printf 'FAIL  inbound 数=%s\n' "$n"; ((fail++)); }
run "config 结构校验" "$JQ" -e '.inbounds|length==6' "$SBX/config.json"
run "reality keypair 不泄露私钥到 URL" bash -c "! grep -q 'AAAAtestpriv' <($SBX/sb url reality-443)"

printf '\n=== 3. 查询与 URL ===\n'
for p in reality-443 hy2-8443 ss-8388 tuic-9443 trojan-10443 vmess-11443; do
  run "url $p" bash -c "$SBX/sb url $p | grep -qv '^$'"
done
run "info by protocol" "$SBX/sb" info ss

printf '\n=== 4. 变更与回滚 ===\n'
run "change port"    "$SBX/sb" change ss-8388 port 8389
run "check after change" "$SBX/sb" check
# 审查 P3：改端口必须同步 tag/文件名（旧名必须消失，不能两套并存）
[[ -f $SBX/inbounds/ss-8389.json && -f $SBX/meta/ss-8389.json ]] && \
  { printf 'PASS  改端口同步文件名\n'; ((pass++)); } || { printf 'FAIL  改端口未同步文件名\n'; ((fail++)); }
[[ ! -e $SBX/inbounds/ss-8388.json && ! -e $SBX/meta/ss-8388.json ]] && \
  { printf 'PASS  旧文件名已清理\n'; ((pass++)); } || { printf 'FAIL  旧文件名残留\n'; ((fail++)); }
tag_in=$(jq -r .tag "$SBX/inbounds/ss-8389.json" 2>/dev/null)
tag_me=$(jq -r .tag "$SBX/meta/ss-8389.json" 2>/dev/null)
[[ $tag_in == ss-8389 && $tag_me == ss-8389 ]] && \
  { printf 'PASS  inbound/meta 的 tag 字段同步\n'; ((pass++)); } || \
  { printf 'FAIL  tag 字段未同步: %s/%s\n' "$tag_in" "$tag_me"; ((fail++)); }
run "config.json inbound tag 同步" "$JQ" -e '.inbounds|any(.tag=="ss-8389")' "$SBX/config.json"
run "新 tag 可定位" "$SBX/sb" info ss-8389
run "旧 tag 不可定位" bash -c "! $SBX/sb info ss-8388 >/dev/null 2>&1"
bash -x "$SBX/sb" del ss-8389 --force >"$SBX/last.out" 2>"$SBX/del.trace"; rc=$?
if ((rc==0)); then printf 'PASS  del with --force\n'; ((pass++)); else printf 'FAIL  del with --force\n'; tail -25 "$SBX/del.trace" | sed 's/^/      /'; ((fail++)); fi
n=$(ls "$SBX/inbounds"/*.json 2>/dev/null | wc -l)
[[ $n -eq 5 ]] && { printf 'PASS  删除后 5 个片段\n'; ((pass++)); } || { printf 'FAIL  删除后片段=%s\n' "$n"; ((fail++)); }
run "rollback last"  "$SBX/sb" rollback --force
n=$(ls "$SBX/inbounds"/*.json 2>/dev/null | wc -l)
[[ $n -eq 6 ]] && { printf 'PASS  回滚后 6 个片段\n'; ((pass++)); } || { printf 'FAIL  回滚后片段=%s\n' "$n"; ((fail++)); }

printf '\n=== 5. 输入校验（应拒绝） ===\n'
run "拒绝非法端口" bash -c "! $SBX/sb add ss 99999 auto >/dev/null 2>&1"
run "拒绝路径穿越" bash -c "! $SBX/sb add vmess 20001 auto 203.0.113.10 ../../etc >/dev/null 2>&1"
run "拒绝未知协议" bash -c "! $SBX/sb add bogus >/dev/null 2>&1"

printf '\n=== 6. 自查修复项回归 ===\n'
# 备份轮转上限 3
BACKUP_KEEP=3 "$SBX/sb" backup >/dev/null 2>&1
BACKUP_KEEP=3 "$SBX/sb" backup >/dev/null 2>&1
BACKUP_KEEP=3 "$SBX/sb" backup >/dev/null 2>&1
BACKUP_KEEP=3 "$SBX/sb" backup >/dev/null 2>&1
nb=$(find "$SBX/backups" -mindepth 1 -maxdepth 1 -type d | wc -l)
[[ $nb -le 3 ]] && { printf 'PASS  备份轮转 <=3（实际 %d）\n' "$nb"; ((pass++)); } || { printf 'FAIL  备份轮转=%d\n' "$nb"; ((fail++)); }
# IP 型 SNI 被接受
run "IP 型 reality SNI" "$SBX/sb" add reality 20443 auto 203.0.113.10
# method 变更同步换密钥且通过真实 check
run "method 变更 128->256" "$SBX/sb" change ss-8389 method 2022-blake3-aes-256-gcm
m=$(jq -r '.method // ""' "$SBX/inbounds/ss-8389.json" 2>/dev/null | tr -d '\r')
[[ $m == 2022-blake3-aes-256-gcm ]] && { printf 'PASS  method 已更新\n'; ((pass++)); } || { printf 'FAIL  method=%s\n' "$m"; ((fail++)); }
# 256 位密钥长度 44
pl=$(jq -r '.pass // ""' "$SBX/meta/ss-8389.json" 2>/dev/null | tr -d '\r')
[[ ${#pl} -eq 44 ]] && { printf 'PASS  256 位密钥 44 字符\n'; ((pass++)); } || { printf 'FAIL  密钥长度=%d\n' "${#pl}"; ((fail++)); }
# 非法 UUID / 非法 base64 密码拒绝
run "拒绝非法 UUID" bash -c "! $SBX/sb add reality 20543 bad-uuid www.microsoft.com >/dev/null 2>&1"
run "拒绝非法 SS 密钥" bash -c "! $SBX/sb add ss 20643 bad-pass 2022-blake3-aes-128-gcm >/dev/null 2>&1"

printf '\n=== 7. 第二轮自查修复项 ===\n'
# change 字段必须与协议匹配，否则会写出 sing-box check 拒绝的 inbound
run "拒绝 reality 改 pass" bash -c "! $SBX/sb change reality-443 pass xxx >/dev/null 2>&1"
run "拒绝 trojan 改 id" bash -c "! $SBX/sb change trojan-10443 id 11111111-2222-4333-8444-555555555555 >/dev/null 2>&1"
run "拒绝 hy2 改 path" bash -c "! $SBX/sb change hy2-8443 path /x >/dev/null 2>&1"
run "logs 非阻塞可读" "$SBX/sb" logs 5
# 权限基线：安装器/合并/回滚/证书四处必须共用同一入口
perm_ok=1
for f in install.sh lib/config.sh lib/common.sh lib/protocols.sh; do
  grep -q 'harden_permissions' "$ROOT/$f" || perm_ok=0
done
[[ $perm_ok == 1 ]] && { printf 'PASS  权限基线统一入口\n'; ((pass++)); } || { printf 'FAIL  权限基线未统一\n'; ((fail++)); }

printf '\n=== 8. 对比增强项 ===\n'
# 模糊匹配：大小写不敏感、唯一命中直接用
run "模糊匹配 VMESS" "$SBX/sb" info VMESS
# 多命中列候选，输入序号可选
run "模糊匹配多候选择一" bash -c "printf '1\n' | $SBX/sb info 44"
# 无参数 + 非 TTY：回退打印帮助，不能卡住
run "无参数非TTY回退帮助" bash -c "$SBX/sb </dev/null | grep -q 数字快捷键"
# gen 干跑：输出 JSON，不落盘、不改服务
before=$(ls "$SBX/inbounds"/*.json 2>/dev/null | wc -l)
run "gen 输出 JSON" bash -c "$SBX/sb gen ss 31000 auto | $JQ -e '.inbound.type==\"shadowsocks\" and .meta.protocol==\"ss\"'"
after=$(ls "$SBX/inbounds"/*.json 2>/dev/null | wc -l)
[[ $before -eq $after ]] && { printf 'PASS  gen 不落盘\n'; ((pass++)); } || { printf 'FAIL  gen 改变了配置数 %s->%s\n' "$before" "$after"; ((fail++)); }
run "gen 拒绝非法端口" bash -c "! $SBX/sb gen ss 99999 auto >/dev/null 2>&1"
# bin 白名单：禁止 run，放行 check
run "bin 禁止 run" bash -c "! $SBX/sb bin run -c $SBX/config.json >/dev/null 2>&1"
run "bin 放行 check" "$SBX/sb" bin check -c "$SBX/config.json"

printf '\n=== 9. 第三轮自查修复项 ===\n'
# 敏感值不进入日志：change pass 只记录"值已隐藏"
logline=$("$SBX/sb" change trojan-10443 pass S3cr3tNew 2>&1 | grep '变更' | head -1)
if grep -q 'S3cr3tNew' <<<"$logline"; then
  printf 'FAIL  change pass 日志泄露明文\n'; ((fail++))
else
  printf 'PASS  change pass 日志已脱敏\n'; ((pass++))
fi
# change ss pass auto 生成与 method 匹配的 base64 密钥长度
"$SBX/sb" change ss-8389 pass auto >/dev/null 2>&1
method=$(jq -r .method "$SBX/meta/ss-8389.json" | tr -d '\r')
plen=$(jq -r .pass "$SBX/meta/ss-8389.json" | tr -d '\r' | awk '{print length($0)}')
if [[ $method == 2022-blake3-aes-256-gcm && $plen -eq 44 ]] || \
   [[ $method == 2022-blake3-aes-128-gcm && $plen -eq 24 ]]; then
  printf 'PASS  SS auto 密钥长度匹配 method（%s/%d）\n' "$method" "$plen"; ((pass++))
else
  printf 'FAIL  SS auto 密钥长度=%s method=%s\n' "$plen" "$method"; ((fail++))
fi
# 卸载同时清理 sb-web 服务单元
grep -q 'sb-web.service' "$ROOT/sb" && { printf 'PASS  卸载清理 sb-web 单元\n'; ((pass++)); } || { printf 'FAIL  卸载未清理 sb-web\n'; ((fail++)); }
# 回滚递归带深度参数，防止无限自递归
grep -q 'depth' "$ROOT/lib/common.sh" && { printf 'PASS  回滚递归深度保护\n'; ((pass++)); } || { printf 'FAIL  回滚缺少递归保护\n'; ((fail++)); }

printf '\n=== 10. 第四次代码审查修复项 ===\n'
# P0：change host 用拆分 local + 直接调用，不再 unbound、证书路径正确写入
chg_out=$("$SBX/sb" change hy2-8443 host 203.0.113.99 2>&1)
if grep -q 'unbound variable' <<<"$chg_out" || grep -q '变更被拒绝' <<<"$chg_out"; then
  printf 'FAIL  change host 仍失败\n'; ((fail++))
else
  certp=$(jq -r '.inbounds[]|select(.tag=="hy2-8443")|.tls.certificate_path//""' "$SBX/config.json")
  if [[ $certp == *203.0.113.99.crt && -s $certp ]]; then
    printf 'PASS  change host 生成正确证书路径\n'; ((pass++))
  else
    printf 'FAIL  change host 证书路径异常: %s\n' "$certp"; ((fail++))
  fi
fi
# P0/P1：ensure_cert 不再用进程替换（子 shell 吞 die）
if grep -q 'read -r cert key insecure < <(ensure_cert' "$ROOT/lib/protocols.sh"; then
  printf 'FAIL  ensure_cert 仍在进程替换中\n'; ((fail++))
else
  printf 'PASS  ensure_cert 改为直接调用\n'; ((pass++))
fi
# P2-4：urlenc 多字节字符按字节编码
u=$(source "$ROOT/lib/protocols.sh" 2>/dev/null; urlenc 中文)
[[ $u == '%E4%B8%AD%E6%96%87' ]] && { printf 'PASS  urlenc 中文正确\n'; ((pass++)); } || { printf 'FAIL  urlenc 中文=%s\n' "$u"; ((fail++)); }
# P3：rand_port 能覆盖高位端口（600 次抽样最大值 > 40000）
maxp=$(source "$ROOT/lib/common.sh" 2>/dev/null; m=0; for i in $(seq 1 600); do p=$(rand_port); ((p>m))&&m=$p; done; echo $m)
(( maxp > 40000 )) && { printf 'PASS  rand_port 覆盖高位（max=%s）\n' "$maxp"; ((pass++)); } || { printf 'FAIL  rand_port 高位缺失（max=%s）\n' "$maxp"; ((fail++)); }
# P2-5：IPv6 字面量校验
ip6=$(source "$ROOT/lib/common.sh" 2>/dev/null; valid_ipv6 2001:db8::1 && echo ok || echo bad)
[[ $ip6 == ok ]] && { printf 'PASS  IPv6 校验\n'; ((pass++)); } || { printf 'FAIL  IPv6 校验\n'; ((fail++)); }
# P2-2：add 时非法 host 被拒绝
add_out=$("$SBX/sb" add hy2 19999 auto 'bad host' 2>&1)
grep -q '域名/IP 非法' <<<"$add_out" && { printf 'PASS  add host 校验\n'; ((pass++)); } || { printf 'FAIL  add host 未校验\n'; ((fail++)); }
# P1：install.sh 把 sb 落地到 SBDIR（sb update 依赖）
grep -q 'install -m 0755.*SBDIR/sb' "$ROOT/install.sh" && { printf 'PASS  install 落地 sb 到 SBDIR\n'; ((pass++)); } || { printf 'FAIL  install 未落地 sb\n'; ((fail++)); }

# P3：目标名称/端口冲突必须拒绝，且不能写坏现有文件
conflict_out=$("$SBX/sb" change ss-8389 port 443 2>&1 || true)
if grep -q '已被配置\|已存在' <<<"$conflict_out" && [[ -f $SBX/meta/ss-8389.json ]]; then
  printf 'PASS  改端口冲突拒绝且无副作用\n'; ((pass++))
else
  printf 'FAIL  改端口冲突未拒绝: %s\n' "$conflict_out"; ((fail++))
fi
# P3：改端口后可回滚到旧 tag/文件名
run "回滚用例：新增 vmess" "$SBX/sb" add vmess 21543 auto 203.0.113.10 /rbws
run "回滚用例：改端口" "$SBX/sb" change vmess-21543 port 21544
run "回滚用例：执行回滚" "$SBX/sb" rollback --force
if [[ -f $SBX/meta/vmess-21543.json && -f $SBX/inbounds/vmess-21543.json && \
      ! -e $SBX/meta/vmess-21544.json && ! -e $SBX/inbounds/vmess-21544.json ]]; then
  printf 'PASS  回滚恢复旧 tag/文件名\n'; ((pass++))
else
  printf 'FAIL  回滚未恢复旧 tag/文件名\n'; ((fail++))
fi

printf '\n=== 11. Web 端增强：标识重命名 ===\n'
run "重命名：新增 trojan" "$SBX/sb" add trojan 21601 auto 203.0.113.20
run "重命名：change name" "$SBX/sb" change trojan-21601 name trojan-alias
if [[ -f $SBX/meta/trojan-alias.json && -f $SBX/inbounds/trojan-alias.json && \
      ! -e $SBX/meta/trojan-21601.json && ! -e $SBX/inbounds/trojan-21601.json ]]; then
  t1=$(jq -r .tag "$SBX/meta/trojan-alias.json" 2>/dev/null)
  t2=$(jq -r '.inbounds[]|select(.tag=="trojan-alias")|.tag' "$SBX/config.json" 2>/dev/null | head -1)
  if [[ $t1 == trojan-alias && $t2 == trojan-alias ]]; then
    printf 'PASS  重命名同步 meta/inbound/config 的 tag\n'; ((pass++))
  else
    printf 'FAIL  重命名后 tag 不一致: meta=%s inbound=%s\n' "$t1" "$t2"; ((fail++))
  fi
else
  printf 'FAIL  重命名未正确迁移文件\n'; ((fail++))
fi
bad_out=$("$SBX/sb" change trojan-alias name 'Bad_Name' 2>&1 || true)
grep -q '名称非法' <<<"$bad_out" && { printf 'PASS  非法标识被拒绝\n'; ((pass++)); } || { printf 'FAIL  非法标识未被拒绝\n'; ((fail++)); }
auto_out=$("$SBX/sb" change trojan-alias name auto 2>&1 || true)
grep -q '不支持 auto' <<<"$auto_out" && { printf 'PASS  name=auto 被拒绝\n'; ((pass++)); } || { printf 'FAIL  name=auto 未被拒绝\n'; ((fail++)); }
run "重命名冲突：新增第二条" "$SBX/sb" add trojan 21602 auto 203.0.113.21
dup_out=$("$SBX/sb" change trojan-21602 name trojan-alias 2>&1 || true)
if grep -q '目标名称已存在' <<<"$dup_out" && [[ -f $SBX/meta/trojan-21602.json && -f $SBX/meta/trojan-alias.json ]]; then
  printf 'PASS  重命名冲突拒绝且无副作用\n'; ((pass++))
else
  printf 'FAIL  重命名冲突未拒绝: %s\n' "$dup_out"; ((fail++))
fi
run "重命名回滚：改名" "$SBX/sb" change trojan-alias name trojan-restored
run "重命名回滚：执行回滚" "$SBX/sb" rollback --force
if [[ -f $SBX/meta/trojan-alias.json && ! -e $SBX/meta/trojan-restored.json ]]; then
  printf 'PASS  重命名可回滚\n'; ((pass++))
else
  printf 'FAIL  重命名回滚失败\n'; ((fail++))
fi
# 输出终端依托的只读白名单命令必须真实可用
for c in version help list backups check status; do
  if "$SBX/sb" "$c" >/dev/null 2>&1; then
    printf 'PASS  终端白名单命令 %s 可用\n' "$c"; ((pass++))
  else
    printf 'FAIL  终端白名单命令 %s 不可用\n' "$c"; ((fail++))
  fi
done

printf '\n结果：PASS=%d FAIL=%d\n' "$pass" "$fail"
exit $((fail>0))
