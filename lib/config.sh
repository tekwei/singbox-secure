#!/usr/bin/env bash
# config.sh - 由碎片段合并生成 config.json，并负责服务生命周期
# 前置：source common.sh

rebuild_config() {
  local tmp built
  mkdir -p "$INDIR" "$TMPI"
  tmp=$(mktemp "$TMPI/cfg.XXXXXX") || { printf 'ERROR: mktemp 失败\n' >&2; return 1; }
  {
    printf '{\n'
    printf '  "log": {"level": "info", "output": "stdout"},\n'
    printf '  "inbounds": ['
    local first=1 f
    for f in "$INDIR"/*.json; do
      [[ -f $f ]] || continue
      if ((first)); then printf '\n'; first=0; else printf ',\n'; fi
      printf '    '
      cat "$f"
    done
    ((first)) || printf '\n  '
    printf '],\n'
    printf '  "outbounds": [{"type": "direct", "tag": "direct"}]\n'
    printf '}\n'
  } > "$tmp"
  # 用 jq 规范化并校验语法；失败则丢弃临时文件
  built=$(mktemp "$TMPI/cfg.XXXXXX") || { printf 'ERROR: mktemp 失败\n' >&2; return 1; }
  if ! jq . "$tmp" > "$built" 2>/dev/null; then
    rm -f "$tmp" "$built"
    printf 'ERROR: 配置合并失败：inbound 片段 JSON 非法\n' >&2
    return 1
  fi
  chmod 600 "$built"
  mv -f "$built" "$CONF"
  harden_permissions
  rm -f "$tmp"
}

service_restart() {
  if systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
    if ! systemctl restart "$SERVICE"; then
      printf 'ERROR: 服务重启失败\n' >&2
      return 1
    fi
  else
    log "systemd 服务未启用，跳过重启（仅生成配置）"
  fi
  return 0
}

service_stop()   { systemctl stop "$SERVICE" || die "停止失败"; }
service_start()  { systemctl start "$SERVICE" || die "启动失败"; }
service_status() {
  systemctl status "$SERVICE" --no-pager -l 2>/dev/null || true
  printf '\n监听端口：\n'
  ss -lntup 2>/dev/null | grep -E "sing-box|:[0-9]+" | head -30 || true
}

# 变更事务：备份 -> 回调 -> 合并 -> 校验 -> 重启；失败自动回滚文件内容
with_transaction() {
  local reason=$1; shift
  # 干跑（sb gen）：不备份、不合并、不校验、不重启，仅执行生成器
  if [[ ${DRY_RUN:-0} == 1 ]]; then
    "$@" || die "干跑生成失败"
    return 0
  fi
  local bid; bid=$(backup_create "$reason")
  # 变更回调失败
  if ! "$@"; then
    warn "变更执行失败，自动回滚"
    rollback "$bid" >/dev/null 2>&1 || true
    die "变更失败，已回滚到 $bid"
  fi
  # 合并失败也要回滚（此前直接 die，备份留着但当前状态被写坏）
  if ! rebuild_config; then
    warn "配置合并失败，自动回滚"
    rollback "$bid" >/dev/null 2>&1 || true
    die "配置合并失败，已回滚到 $bid"
  fi
  if ! validate_config; then
    warn "配置校验失败，自动回滚变更"
    rollback "$bid" >/dev/null 2>&1 || true
    die "变更被拒绝：sing-box check 未通过，已回滚到 $bid"
  fi
  # 关键：重启失败同样回滚。否则"校验通过"的新配置会让服务起不来。
  if ! service_restart; then
    warn "服务重启失败，自动回滚"
    rollback "$bid" >/dev/null 2>&1 || true
    die "服务重启失败，已回滚到 $bid"
  fi
  ok "变更完成（备份 $bid）"
}
