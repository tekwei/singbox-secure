#!/usr/bin/env bash
# protocols.sh - 六项协议的 inbound JSON / 元数据 / 客户端 URL 生成
# 前置：source common.sh; source config.sh

# ---------- 通用工具 ----------
urlenc() {
  # 修复（审查 P2-4）：LC_ALL=C 让 ${s:i:1} 按字节切分、printf 按字节取码点，
  # 否则中文/é 等多字节字符被截断成错误编码（如 中文 -> %E4%E6）。
  local LC_ALL=C
  local s=$1 out='' i c hex
  for ((i=0; i<${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [A-Za-z0-9_.~-]) out+=$c ;;
      *) LC_ALL=C printf -v hex '%%%02X' "'$c" 2>/dev/null && out+=$hex ;;
    esac
  done
  printf '%s' "$out"
}

b64url() { openssl base64 -A 2>/dev/null | tr '+/' '-_' | tr -d '='; }

reality_keypair() {
  local kp priv pub
  kp=$("$BIN" generate reality-keypair 2>/dev/null) || die "无法生成 REALITY 密钥对"
  if priv=$(printf '%s' "$kp" | jq -r '.private_key // empty' 2>/dev/null) && [[ -n $priv ]]; then
    pub=$(printf '%s' "$kp" | jq -r '.public_key')
  else
    priv=$(printf '%s\n' "$kp" | awk -F': *' '/Private/{print $2; exit}')
    pub=$(printf '%s\n' "$kp" | awk -F': *' '/Public/{print $2; exit}')
  fi
  [[ -n $priv && -n $pub ]] || die "REALITY 密钥对解析失败"
  printf '%s %s' "$priv" "$pub"
}

# 确保 TLS 证书存在。
# 修复（审查 P0/P1）：原先 local host=$1 cert="$CDIR/$host.crt" 在同一 local 语句里，
# $host 展开早于赋值，动态作用域下调用方恰好有同名 host 才"碰巧"正常；change host
# 的调用方没有该变量，set -u 下直接 unbound。改为分两条 local。
# 同时不再用进程替换（子 shell 吞掉 die），改为直接调用 + 全局变量回传结果，
# 这样证书生成失败能真正中断主流程，且 host 含空格时路径不会按空白被切碎。
# 结果写入全局变量：CERT_PATH / KEY_PATH / CERT_INSECURE
CERT_PATH= KEY_PATH= CERT_INSECURE=
ensure_cert() {
  local host=$1
  local cert="$CDIR/$host.crt" key="$CDIR/$host.key"
  # 干跑（sb gen）：不落盘、不建目录，只返回占位路径
  if [[ ${DRY_RUN:-0} == 1 ]]; then
    CERT_PATH="/etc/sing-box/certs/$host.crt"
    KEY_PATH="/etc/sing-box/certs/$host.key"
    CERT_INSECURE=1
    return 0
  fi
  mkdir -p "$CDIR" || die "无法创建证书目录 $CDIR"
  # 修复（审查 BUG-12）：原逻辑只在证书文件缺失时生成，固定 90 天无到期检测，
  # 三个月后过期仅严格客户端报错、sb status 无任何提示。这里加剩余天数检测：
  # 剩余 < 30 天自动重签，避免静默过期。
  local need_gen=0
  if [[ ! -s $cert || ! -s $key ]]; then
    need_gen=1
  elif have_cmd openssl; then
    local enddate endepoch now remaining
    enddate=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)
    if [[ -z $enddate ]] || ! endepoch=$(date -d "$enddate" +%s 2>/dev/null); then
      need_gen=1   # 读不出有效期视为无效证书，重签
    else
      now=$(date +%s)
      remaining=$(( (endepoch - now) / 86400 ))
      if (( remaining < 30 )); then
        log "证书 $host 剩余 $remaining 天（<30），自动重签"
        need_gen=1
      fi
    fi
  fi
  if (( need_gen )); then
    log "为 $host 生成自签 ECDSA P-256 证书（90 天）"
    local san
    if valid_ip "$host"; then
      san="IP:$host"          # IPv4 与 IPv6 字面量都用 IP SAN
    else
      san="DNS:$host"
    fi
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
      -days 90 -nodes -sha256 \
      -subj "/CN=$host" -addext "subjectAltName=$san" \
      -keyout "$key" -out "$cert" >/dev/null 2>&1 || die "证书生成失败（host: $host）"
    chmod 600 "$key"; chmod 644 "$cert"
  fi
  # 统一走权限基线：证书私钥对 RUN_USER 组可读，目录可被其穿越
  harden_permissions
  CERT_PATH=$cert KEY_PATH=$key CERT_INSECURE=1
}

write_meta() {
  local tag=$1; shift
  # 干跑：只捕获生成的元数据 JSON，不写文件
  if [[ ${DRY_RUN:-0} == 1 ]]; then
    GEN_META=$(jq -n -c --arg tag "$tag" "$@") || die "meta JSON 非法：$tag"
    return 0
  fi
  local tmp; tmp=$(mktemp "$TMPI/meta.XXXXXX")
  jq -n --arg tag "$tag" "$@" > "$tmp"
  mv -f "$tmp" "$MDIR/$tag.json"
  chmod 600 "$MDIR/$tag.json"
}

write_inbound() {
  local tag=$1 json=$2
  # 干跑：只捕获生成的 inbound JSON，不写文件
  if [[ ${DRY_RUN:-0} == 1 ]]; then
    GEN_INBOUND=$(printf '%s\n' "$json" | jq -c .) || die "inbound JSON 非法：$tag"
    return 0
  fi
  local tmp; tmp=$(mktemp "$TMPI/in.XXXXXX")
  printf '%s\n' "$json" | jq . > "$tmp" || die "inbound JSON 非法：$tag"
  mv -f "$tmp" "$INDIR/$tag.json"
  chmod 600 "$INDIR/$tag.json"
}

# ---------- Reality ----------
add_reality() {
  local tag=$1 port=$2 uuid=$3 sni=$4
  local kp priv pub short
  kp=$(reality_keypair); priv=${kp%% *}; pub=${kp##* }
  short=$(rand_hex 4)
  write_inbound "$tag" "$(jq -n \
    --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" \
    --arg sni "$sni" --arg priv "$priv" --arg short "$short" '{
      type:"vless", tag:$tag, listen:"::", listen_port:$port,
      users:[{uuid:$uuid, flow:"xtls-rprx-vision"}],
      tls:{enabled:true, server_name:$sni, reality:{
        enabled:true, handshake:{server:$sni, server_port:443},
        private_key:$priv, short_id:$short
      }}
    }')"
  write_meta "$tag" \
    --argjson port "$port" --arg protocol reality --arg uuid "$uuid" \
    --arg host "$(server_ip)" --arg sni "$sni" --arg pbk "$pub" --arg sid "$short" \
    --arg flow xtls-rprx-vision --arg created "$(date -u +%FT%TZ)" \
    '{tag:$tag, protocol:$protocol, port:$port, uuid:$uuid, host:$host, sni:$sni,
      pbk:$pbk, sid:$sid, flow:$flow, created:$created}'
}

# ---------- Hysteria2 ----------
add_hy2() {
  local tag=$1 port=$2 pass=$3 host=$4
  # 直接调用（非进程替换）：证书生成失败可经 die 中断，且 host 含空格不切碎
  ensure_cert "$host"; local cert=$CERT_PATH key=$KEY_PATH insecure=$CERT_INSECURE
  write_inbound "$tag" "$(jq -n \
    --arg tag "$tag" --argjson port "$port" --arg pass "$pass" \
    --arg cert "$cert" --arg key "$key" --arg sni "$host" '{
      type:"hysteria2", tag:$tag, listen:"::", listen_port:$port,
      users:[{password:$pass}],
      tls:{enabled:true, server_name:$sni, certificate_path:$cert, key_path:$key},
      masquerade:"https://www.microsoft.com"
    }')"
  write_meta "$tag" \
    --argjson port "$port" --arg protocol hy2 --arg pass "$pass" \
    --arg host "$host" --arg sni "$host" --arg insecure "$insecure" \
    --arg created "$(date -u +%FT%TZ)" \
    '{tag:$tag, protocol:$protocol, port:$port, pass:$pass, host:$host,
      sni:$sni, insecure:$insecure, created:$created}'
}

# ---------- Shadowsocks 2022 ----------
add_ss() {
  local tag=$1 port=$2 method=$3 explicit_pass=${4:-auto}
  local pass
  if [[ $explicit_pass != auto && -n $explicit_pass ]]; then
    pass=$explicit_pass
    case $method in
      2022-blake3-aes-128-gcm) ((${#pass} == 24)) || die "SS2022-128 密码须为 base64 24 字符（16 字节密钥）" ;;
      2022-blake3-aes-256-gcm) ((${#pass} == 44)) || die "SS2022-256 密码须为 base64 44 字符（32 字节密钥）" ;;
    esac
    valid_b64 "$pass" || die "SS2022 密码须为合法 base64"
  else
  case $method in
    # 2022-blake3-aes-128-gcm 需要 16 字节密钥（base64 24 字符，含 ==）
    2022-blake3-aes-128-gcm) pass=$(openssl rand -base64 16) ;;
    # 2022-blake3-aes-256-gcm 需要 32 字节密钥（base64 44 字符，含 =）
    2022-blake3-aes-256-gcm) pass=$(openssl rand -base64 32) ;;
    *) pass=$(openssl rand -base64 16) ;;
  esac
  fi
  write_inbound "$tag" "$(jq -n \
    --arg tag "$tag" --argjson port "$port" --arg method "$method" --arg pass "$pass" '{
      type:"shadowsocks", tag:$tag, listen:"::", listen_port:$port,
      method:$method, password:$pass
    }')"
  write_meta "$tag" \
    --argjson port "$port" --arg protocol ss --arg pass "$pass" \
    --arg method "$method" --arg host "$(server_ip)" \
    --arg created "$(date -u +%FT%TZ)" \
    '{tag:$tag, protocol:$protocol, port:$port, pass:$pass, method:$method,
      host:$host, insecure:"1", created:$created}'
}

# ---------- TUIC v5 ----------
add_tuic() {
  local tag=$1 port=$2 uuid=$3 host=$4
  local pass; pass=$(rand_hex 16)
  # 直接调用（非进程替换）：证书生成失败可经 die 中断，且 host 含空格不切碎
  ensure_cert "$host"; local cert=$CERT_PATH key=$KEY_PATH insecure=$CERT_INSECURE
  write_inbound "$tag" "$(jq -n \
    --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" --arg pass "$pass" \
    --arg cert "$cert" --arg key "$key" --arg sni "$host" '{
      type:"tuic", tag:$tag, listen:"::", listen_port:$port,
      users:[{uuid:$uuid, password:$pass}],
      tls:{enabled:true, server_name:$sni, certificate_path:$cert, key_path:$key,
           alpn:["h3"]},
      congestion_control:"bbr", auth_timeout:"3s", zero_rtt_handshake:true
    }')"
  write_meta "$tag" \
    --argjson port "$port" --arg protocol tuic --arg uuid "$uuid" --arg pass "$pass" \
    --arg host "$host" --arg sni "$host" --arg insecure "$insecure" \
    --arg created "$(date -u +%FT%TZ)" \
    '{tag:$tag, protocol:$protocol, port:$port, uuid:$uuid, pass:$pass,
      host:$host, sni:$sni, insecure:$insecure, created:$created}'
}

# ---------- Trojan ----------
add_trojan() {
  local tag=$1 port=$2 pass=$3 host=$4
  # 直接调用（非进程替换）：证书生成失败可经 die 中断，且 host 含空格不切碎
  ensure_cert "$host"; local cert=$CERT_PATH key=$KEY_PATH insecure=$CERT_INSECURE
  write_inbound "$tag" "$(jq -n \
    --arg tag "$tag" --argjson port "$port" --arg pass "$pass" \
    --arg cert "$cert" --arg key "$key" --arg sni "$host" '{
      type:"trojan", tag:$tag, listen:"::", listen_port:$port,
      users:[{password:$pass}],
      tls:{enabled:true, server_name:$sni, certificate_path:$cert, key_path:$key}
    }')"
  write_meta "$tag" \
    --argjson port "$port" --arg protocol trojan --arg pass "$pass" \
    --arg host "$host" --arg sni "$host" --arg insecure "$insecure" \
    --arg created "$(date -u +%FT%TZ)" \
    '{tag:$tag, protocol:$protocol, port:$port, pass:$pass, host:$host,
      sni:$sni, insecure:$insecure, created:$created}'
}

# ---------- VMess over WebSocket + TLS ----------
add_vmess() {
  local tag=$1 port=$2 uuid=$3 host=$4 path=$5
  # 直接调用（非进程替换）：证书生成失败可经 die 中断，且 host 含空格不切碎
  ensure_cert "$host"; local cert=$CERT_PATH key=$KEY_PATH insecure=$CERT_INSECURE
  write_inbound "$tag" "$(jq -n \
    --arg tag "$tag" --argjson port "$port" --arg uuid "$uuid" \
    --arg cert "$cert" --arg key "$key" --arg sni "$host" --arg path "$path" '{
      type:"vmess", tag:$tag, listen:"::", listen_port:$port,
      users:[{uuid:$uuid}],
      transport:{type:"ws", path:$path, headers:{}},
      tls:{enabled:true, server_name:$sni, certificate_path:$cert, key_path:$key}
    }')"
  write_meta "$tag" \
    --argjson port "$port" --arg protocol vmess --arg uuid "$uuid" \
    --arg host "$host" --arg sni "$host" --arg path "$path" \
    --arg insecure "$insecure" --arg created "$(date -u +%FT%TZ)" \
    '{tag:$tag, protocol:$protocol, port:$port, uuid:$uuid, host:$host,
      sni:$sni, path:$path, insecure:$insecure, created:$created}'
}

# 扫描所有证书有效期，剩余 < 15 天告警（供 sb status / sb check 调用）。
# 不修改任何文件，仅输出 WARN 到 stderr。
cert_expiry_warn() {
  have_cmd openssl || return 0
  local f enddate endepoch now remaining days
  now=$(date +%s)
  for f in "$CDIR"/*.crt; do
    [[ -f $f ]] || continue
    enddate=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
    [[ -n $enddate ]] || continue
    endepoch=$(date -d "$enddate" +%s 2>/dev/null) || continue
    remaining=$(( (endepoch - now) / 86400 ))
    days=$remaining
    (( days < 0 )) && days="已过期 $((-remaining)) 天"
    if (( remaining < 15 )); then
      warn "证书 $(basename "$f") $days（会在变更时自动重签，或手动删除后重建）"
    fi
  done
}

# ---------- 客户端 URL ----------
build_url() {
  local mf=$1
  local p uuid pass host port sni pbk sid flow path method insecure
  p=$(jq -r .protocol "$mf")
  uuid=$(jq -r '.uuid // ""' "$mf"); pass=$(jq -r '.pass // ""' "$mf")
  host=$(jq -r '.host // .sni // ""' "$mf"); port=$(jq -r .port "$mf")
  # 修复（审查 P2-5）：IPv6 字面量在 URL 的 authority 段必须加方括号
  [[ $host == *:* && $host != \[*\] ]] && host="[$host]"
  sni=$(jq -r '.sni // ""' "$mf"); pbk=$(jq -r '.pbk // ""' "$mf")
  sid=$(jq -r '.sid // ""' "$mf"); flow=$(jq -r '.flow // ""' "$mf")
  path=$(jq -r '.path // ""' "$mf"); method=$(jq -r '.method // ""' "$mf")
  insecure=$(jq -r '.insecure // "0"' "$mf")
  local frag; frag=$(urlenc "$(jq -r .tag "$mf")")
  local q=""
  case $p in
    reality)
      q="encryption=none&flow=$(urlenc "$flow")&security=reality&sni=$(urlenc "$sni")&fp=chrome&pbk=$(urlenc "$pbk")&sid=$(urlenc "$sid")&type=tcp"
      printf 'vless://%s@%s:%s?%s#%s\n' "$uuid" "$host" "$port" "$q" "$frag" ;;
    hy2)
      [[ $insecure == 1 ]] && q="sni=$(urlenc "$sni")&insecure=1" || q="sni=$(urlenc "$sni")"
      printf 'hysteria2://%s@%s:%s?%s#%s\n' "$(urlenc "$pass")" "$host" "$port" "$q" "$frag" ;;
    ss)
      local up; up=$(printf '%s:%s' "$method" "$pass" | b64url)
      printf 'ss://%s@%s:%s#%s\n' "$up" "$host" "$port" "$frag" ;;
    tuic)
      q="congestion_control=bbr&alpn=h3&sni=$(urlenc "$sni")"
      [[ $insecure == 1 ]] && q+='&insecure=1'
      printf 'tuic://%s:%s@%s:%s?%s#%s\n' "$uuid" "$(urlenc "$pass")" "$host" "$port" "$q" "$frag" ;;
    trojan)
      q="security=tls&sni=$(urlenc "$sni")&type=tcp"
      [[ $insecure == 1 ]] && q+='&allowInsecure=1'
      printf 'trojan://%s@%s:%s?%s#%s\n' "$(urlenc "$pass")" "$host" "$port" "$q" "$frag" ;;
    vmess)
      # vmess 的 add 字段要纯 IPv6（不带 URL 方括号）
      local add_host=${host#[} ; add_host=${add_host%]}
      local vm; vm=$(jq -n -c --arg ps "$(jq -r .tag "$mf")" --arg add "$add_host" \
        --argjson port "$port" --arg id "$uuid" --arg path "$path" --arg sni "$sni" \
        '{v:"2", ps:$ps, add:$add, port:$port, id:$id, aid:0, net:"ws",
          type:"none", host:$add, path:$path, tls:"tls", sni:$sni,
          "skip-cert-verify":true}' | openssl base64 -A)
      printf 'vmess://%s\n' "$vm" ;;
    *) die "未知协议：$p" ;;
  esac
}
