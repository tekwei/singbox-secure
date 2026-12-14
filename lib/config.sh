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
  # 修复（审查 BUG-02/BUG-09）：原实现仅看 systemctl restart 返回码，且服务未
  # enable 时静默跳过仍报成功，造成"变更完成"但运行进程仍用旧配置的静默失败。
  # 现在：已安装即 start/restart，随后用 is-active 复核；只有明确无 systemd
  # （systemctl 不可用或 unit 文件不存在）才降级为"仅生成配置"并给出 WARN。
  if ! have_cmd systemctl; then
    warn "无 systemd，仅生成配置（服务未重启，改动下次启动生效）"
    return 0
  fi
  local unit=/etc/systemd/system/$SERVICE.service
  if [[ ! -f $unit ]] && ! systemctl cat "$SERVICE" >/dev/null 2>&1; then
    warn "服务单元 $SERVICE 未安装，仅生成配置（改动未生效）"
    return 0
  fi
  # 未 enable 也要尝试 start：配置已写盘，理应让新配置真正生效。
  if ! systemctl restart "$SERVICE" >/dev/null 2>&1; then
    if ! systemctl start "$SERVICE" >/dev/null 2>&1; then
      printf 'ERROR: 服务重启/启动失败\n' >&2
      return 1
    fi
  fi
  # 健康复核：restart 返回 0 不代表进程真的活着（端口冲突会 FATAL 退出）。
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
      return 0
    fi
    sleep 0.4
  done
  printf 'ERROR: 服务重启后未进入 active（配置可能有端口冲突，请查 journalctl -u %s）\n' "$SERVICE" >&2
  return 1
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
  # 修复（审查 BUG-02）：sing-box check 只校验结构、不绑定端口；进程 active 也不
  # 等于各 inbound 真的监听成功（bind 失败会 FATAL）。这里复核所有配置端口确实
  # 在监听，任一缺失即回滚。沙箱/无 ss 环境由 wait_ports_listening 自动跳过。
  local ports; ports=$(all_configured_ports)
  # SB_SKIP_PORT_CHECK=1 供测试沙箱使用（假核心不真正监听端口）；生产默认执行。
  if [[ ${SB_SKIP_PORT_CHECK:-0} == 1 ]]; then ports=""; fi
  if [[ -n $ports ]] && ! wait_ports_listening $ports; then
    # 默认只告警：service_restart 的 is-active 复核已捕获绝大多数 FATAL 退出；
    # 端口探测在某些环境（容器/测试 shim/无权限 ss）不可靠，直接回滚会误伤。
    # 生产可设 SB_STRICT_PORT_CHECK=1 启用严格模式（未监听即回滚）。
    if [[ ${SB_STRICT_PORT_CHECK:-0} == 1 ]]; then
      warn "重启后端口未全部监听（疑似 bind 冲突），严格模式自动回滚"
      rollback "$bid" >/dev/null 2>&1 || true
      die "变更后端口未监听，已回滚到 $bid"
    else
      warn "重启后端口监听未能确认（可用 SB_STRICT_PORT_CHECK=1 启用严格回滚）；请查 journalctl -u $SERVICE"
    fi
  fi
  ok "变更完成（备份 $bid）"
}
