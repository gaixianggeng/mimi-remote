#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE_NAME="mimi-remote.service"

usage() {
  cat <<'USAGE'
用法：
  bash ./scripts/install-linux.sh [install|upgrade|rollback|uninstall|--self-test] [--pair]

命令：
  install     默认。从当前已解压的 Release 包安装；已有版本会自动备份。
  upgrade     与 install 使用同一安全替换流程，语义上表示升级。
  rollback    恢复上一版 agentd、Tailcat 辅助程序和 systemd 模板。
  uninstall   停用并移除 user-systemd 服务与安装文件；保留配置和 Token。
  --self-test 只运行参数、架构和版本校验，不修改系统。

约束：
  - install/upgrade 默认只启动核心服务，可显式传入 --pair 按当前可用连接方式请求短期配对码。
  - 只支持普通 Linux 用户的 systemd user service，不要使用 sudo。
  - install/upgrade 必须在官方 Release 包解压目录中执行。
  - 自定义 AGENTD_CONFIG 或 XDG_CONFIG_HOME 不适用当前固定 service 模板。
USAGE
}

fail() {
  echo "Linux 安装失败：$1" >&2
  return 1
}

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    fail "缺少命令 $1。"
  fi
}

# 诊断输出会进入终端或 CI 日志，因此即使 agentd 已经做过一次去敏，安装器仍做兜底。
# 同时限制单行长度，避免异常日志把安装输出撑爆。
redact_diagnostic_line() (
  local value="${1:0:2048}"
  local sensitive_pattern='(token|secret|password|authorization|access[_-]?token|pair_sig)"?[[:space:]]*[:=：][[:space:]]*"?(bearer[[:space:]]+)?[^[:space:],;"&]+|bearer[[:space:]]+[^[:space:],;"&]+'
  local match prefix suffix
  local replacement

  shopt -s nocasematch
  for ((replacement = 0; replacement < 16; replacement++)); do
    if [[ ! "$value" =~ $sensitive_pattern ]]; then
      break
    fi
    match="${BASH_REMATCH[0]}"
    prefix="${value%%"$match"*}"
    suffix="${value#*"$match"}"
    value="${prefix}<redacted>${suffix}"
  done
  printf '%s\n' "$value"
)

print_bounded_redacted_lines() {
  local content="$1"
  local max_lines="$2"
  local empty_message="$3"
  local line
  local line_count=0

  if [[ -z "$content" ]]; then
    echo "$empty_message"
    return
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line_count" -ge "$max_lines" ]]; then
      echo "...诊断输出已截断..."
      return
    fi
    redact_diagnostic_line "$line"
    line_count=$((line_count + 1))
  done <<<"$content"
}

print_readiness_diagnostics() {
  local status_json="$1"
  local status_stderr="$2"
  local journal_output

  echo "就绪检查失败，最后一次去敏状态摘要："
  print_bounded_redacted_lines "$status_json" 40 "（agentd status 没有返回 JSON）"
  if [[ -n "$status_stderr" ]]; then
    echo "agentd status 错误："
    print_bounded_redacted_lines "$status_stderr" 20 "（无）"
  fi

  echo "systemd 最近 80 行去敏日志："
  journal_output="$(journalctl --user -u "$SERVICE_NAME" -n 80 --no-pager 2>&1 || true)"
  print_bounded_redacted_lines "$journal_output" 80 "（journalctl 没有返回日志）"
}

print_path_hint() {
  local install_dir="$1"
  if [[ ":${PATH:-}:" == *":$install_dir:"* ]]; then
    return
  fi

  echo
  echo "当前 shell 的 PATH 尚未包含 ${install_dir}；安装器不会修改 shell rc。"
  echo '需要直接使用 agentd 命令时，先运行：'
  echo '  export PATH="$HOME/.local/bin:$PATH"'
}

normalize_arch() {
  case "$1" in
    x86_64|amd64)
      echo "amd64"
      ;;
    aarch64|arm64)
      echo "arm64"
      ;;
    *)
      return 1
      ;;
  esac
}

validate_release_version() {
  local version="$1"
  [[ "$version" != "devel" && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]
}

path_exists() {
  [[ -e "$1" || -L "$1" ]]
}

manage_linux_tray() {
  local tray_mode="$1"
  local tray_helper="$ROOT_DIR/scripts/install-linux-tray.sh"
  if [[ "$tray_mode" == rollback || "$tray_mode" == uninstall ]]; then
    tray_helper="$HOME/.local/share/mimi-remote/install-linux-tray.sh"
  fi
  [[ -f "$tray_helper" ]] || return 0
  bash "$tray_helper" "$tray_mode" 9>&-
}

uninstall_linux() {
  local destination_binary="$1"
  local previous_binary="$2"
  local destination_service="$3"
  local previous_service="$4"
  local installed_helper="$5"
  local config_dir="$6"
  local destination_tailcat="$HOME/.local/bin/mimi-tailcat-experiment"
  local installed_path
  local has_installed_file="0"

  for installed_path in \
    "$destination_binary" \
    "$previous_binary" \
    "$destination_tailcat" \
    "${destination_tailcat}.previous" \
    "${destination_tailcat}.previous.absent" \
    "$destination_service" \
    "$previous_service" \
    "$installed_helper"; do
    if path_exists "$installed_path"; then
      has_installed_file="1"
      break
    fi
  done

  if [[ "$has_installed_file" == "0" ]]; then
    manage_linux_tray uninstall
    echo "Mimi Remote Linux 已处于未安装状态。"
  else
    if path_exists "$destination_service"; then
      # 必须先证明服务已停止且不会再自启，才能移除 unit 和二进制。
      # 否则可能留下仍在运行、但已无法用原命令管理的进程。
      if ! systemctl --user stop "$SERVICE_NAME"; then
        fail "停止 $SERVICE_NAME 失败，未删除任何安装文件。"
        return 1
      fi
      if ! systemctl --user disable "$SERVICE_NAME"; then
        fail "禁用 $SERVICE_NAME 失败，未删除任何安装文件。"
        return 1
      fi
    fi

    manage_linux_tray uninstall

    # 先用 daemon-reload 作为 systemd manager 的破坏性操作前置检查；
    # 删除 unit 后再 reload 一次，确保 manager 不保留已卸载的 unit 定义。
    systemctl --user daemon-reload
    rm -f -- \
      "$destination_service" \
      "$previous_service"
    systemctl --user daemon-reload
    rm -f -- \
      "$destination_binary" \
      "$previous_binary" \
      "$destination_tailcat" \
      "${destination_tailcat}.previous" \
      "${destination_tailcat}.previous.absent" \
      "$installed_helper"
    echo "Mimi Remote Linux uninstall 完成。"
  fi

  # 旧版托盘卸载程序可能留下此目录。只移除空目录，保留用户文件。
  rmdir -- "${XDG_DATA_HOME:-$HOME/.local/share}/mimi-remote/icons" 2>/dev/null || true
  echo "卸载不会停止独立运行的 Codex App Server。它可能仍在后台运行。"
  echo "已保留 installer.lock，用于防止后续安装、回滚或卸载同时运行。"
  echo "已保留配置和 Token：$config_dir"
  echo "如确认不再使用，可手动永久删除配对凭据："
  echo '  rm -rf -- "$HOME/.config/mimi-remote"'
}

self_test() {
  [[ "$(normalize_arch x86_64)" == "amd64" ]]
  [[ "$(normalize_arch aarch64)" == "arm64" ]]
  if normalize_arch mips64 >/dev/null 2>&1; then
    fail "不支持的架构没有被拒绝。"
  fi
  validate_release_version "0.1.0"
  validate_release_version "0.1.1-rc.1"
  if validate_release_version "devel"; then
    fail "devel 构建没有被拒绝。"
  fi
  if validate_release_version "not-a-version"; then
    fail "非法版本没有被拒绝。"
  fi
  [[ "$(redact_diagnostic_line 'Token：self-test-secret')" == "<redacted>" ]] \
    || fail "中文 Token 诊断没有被去敏。"
  [[ "$(redact_diagnostic_line 'authorization=Bearer self-test-secret')" == "<redacted>" ]] \
    || fail "Bearer 诊断没有被去敏。"
  echo "Linux Release 安装脚本自测通过。"
}

main() {
  local mode="${1:-install}"
  local request_pair=0
  if [[ $# == 2 && "$2" == --pair && ( "$mode" == install || "$mode" == upgrade ) ]]; then
    request_pair=1
  elif [[ $# -gt 1 ]]; then
    usage >&2
    return 2
  fi
  case "$mode" in
    install|upgrade|rollback|uninstall)
      ;;
    --self-test)
      self_test
      return
      ;;
    -h|--help)
      usage
      return
      ;;
    *)
      usage >&2
      return 2
      ;;
  esac

  [[ "$(uname -s)" == "Linux" ]] || fail "仅支持 Linux；macOS 请使用 Homebrew。"
  [[ "${EUID:-$(id -u)}" != "0" ]] || fail "不得使用 root 或 sudo，请以实际登录用户运行。"
  [[ -n "${HOME:-}" ]] || fail "HOME 未设置。"
  [[ -z "${AGENTD_CONFIG:-}" ]] || fail "检测到 AGENTD_CONFIG；当前 systemd 模板只使用默认配置路径。"
  if [[ -n "${XDG_CONFIG_HOME:-}" && "$XDG_CONFIG_HOME" != "$HOME/.config" ]]; then
    fail "XDG_CONFIG_HOME=$XDG_CONFIG_HOME 与当前 systemd 模板的 $HOME/.config 不一致。"
  fi

  local destination_binary="$HOME/.local/bin/agentd"
  local previous_binary="$HOME/.local/bin/agentd.previous"
  local destination_service="$HOME/.config/systemd/user/$SERVICE_NAME"
  local previous_service="$HOME/.config/systemd/user/${SERVICE_NAME}.previous"
  local config_dir="$HOME/.config/mimi-remote"
  local config_path="$HOME/.config/mimi-remote/config.json"
  local legacy_config="$HOME/.config/codex-ipad-agent/config.json"
  local installed_helper="$HOME/.local/share/mimi-remote/install-linux.sh"
  local source_binary="$ROOT_DIR/agentd"
  local source_service="$ROOT_DIR/packaging/systemd/mimi-remote.service"
  local destination_tailcat="$HOME/.local/bin/mimi-tailcat-experiment"
  local previous_tailcat="${destination_tailcat}.previous"
  local previous_tailcat_absent="${previous_tailcat}.absent"
  local source_tailcat="$ROOT_DIR/mimi-tailcat-experiment"
  local source_has_tailcat="1"

  # A failed transaction may restore both live files and .previous backups.
  # Serialize all installations of this user, including uninstall and rollback.
  # Keep the lock inode even after uninstall so another process cannot replace it.
  require_command flock
  mkdir -p "$HOME/.local/share/mimi-remote"
  exec 9>>"$HOME/.local/share/mimi-remote/installer.lock"
  flock -n 9 || fail "另一个安装或恢复操作仍在运行。"

  local command_name
  if [[ "$mode" == "uninstall" ]]; then
    for command_name in rm systemctl; do
      require_command "$command_name"
    done
    uninstall_linux \
      "$destination_binary" \
      "$previous_binary" \
      "$destination_service" \
      "$previous_service" \
      "$installed_helper" \
      "$config_dir"
    return
  fi

  for command_name in cmp env id install journalctl mkdir mktemp mv rm sleep systemctl uname; do
    require_command "$command_name"
  done
  normalize_arch "$(uname -m)" >/dev/null \
    || fail "仅支持 Linux amd64/arm64，当前架构为 $(uname -m)。"

  if [[ "$mode" == "rollback" ]]; then
    source_binary="$previous_binary"
    source_service="$previous_service"
    source_tailcat="$previous_tailcat"
    if [[ -f "$previous_tailcat_absent" && ! -e "$previous_tailcat" ]]; then
      source_has_tailcat="0"
    elif [[ ! -x "$source_tailcat" || -e "$previous_tailcat_absent" ]]; then
      fail "上一版 Tailcat 备份不完整；请从目标版本的完整 Release 包重新安装。"
    fi
    [[ -x "$source_binary" ]] || fail "缺少 ${previous_binary}，无法回滚。"
    [[ -f "$source_service" ]] || fail "缺少 ${previous_service}，无法回滚 service 模板。"
  else
    [[ -x "$source_binary" ]] \
      || fail "当前目录不是完整 Release 包：缺少可执行的 agentd。"
    [[ -f "$source_service" ]] \
      || fail "当前目录不是完整 Release 包：缺少 systemd 模板。"
  fi

  local source_version
  source_version="$("$source_binary" version)" \
    || fail "agentd 无法在当前机器执行，可能下载了错误架构的归档。"
  validate_release_version "$source_version" \
    || fail "拒绝安装非正式版本：${source_version}。"

  if [[ "$source_has_tailcat" == "1" ]]; then
    [[ -x "$source_tailcat" ]] \
      || fail "Release 包缺少可执行的 mimi-tailcat-experiment；请重新下载完整 Linux Release 包。"
    local tailcat_version
    tailcat_version="$("$source_tailcat" version)" \
      || fail "Tailcat 辅助程序无法执行，请下载匹配当前架构的完整 Release 包。"
    [[ "$tailcat_version" == "$source_version" ]] \
      || fail "Tailcat 与 agentd 版本不一致；请使用同一 Release 包重新安装。"
  fi

  local work_dir
  work_dir="$(mktemp -d "$HOME/.local/share/mimi-remote/.installer.XXXXXXXX")"
  local transaction_started="0"
  local completed="0"
  local had_binary="0"
  local had_service="0"
  local had_tailcat="0"
  local was_enabled="0"
  local was_active="0"
  local fresh_install="0"
  local app_server_ssh_target="${AGENTD_APP_SERVER_SSH_TARGET:-}"
  # 只有显式 SSH 远端时才有元素；展开处用 ${arr[@]+"${arr[@]}"}，因为 bash 3.2
  # 在 set -u 下把空数组当作未绑定变量（Release 的 macOS 校验用的就是 /bin/bash 3.2）。
  local setup_transport_args=()
  if [[ -n "$app_server_ssh_target" ]]; then
    setup_transport_args=(--app-server-ssh-target "$app_server_ssh_target")
  fi

  # 连同上一版备份一起快照；失败升级不能覆盖用户原先可用的回滚版本。
  local transaction_paths=("$destination_binary" "$destination_tailcat" "$destination_service"
    "$previous_binary" "$previous_tailcat" "$previous_tailcat_absent" "$previous_service")
  local transaction_modes=(755 755 644 755 755 644 644)

  cleanup() {
    rm -rf "$work_dir"
    local path
    for path in "${transaction_paths[@]}"; do
      rm -f "${path}.new.$$" "${path}.restore.$$"
    done
  }

  # 旧版 check-config 可能迁移本地配置，只允许它改写私有暂存副本。
  check_saved_config() {
    local binary="$1" check_dir="$work_dir/compat" source_config="$config_path"
    if ! path_exists "$source_config"; then
      source_config="$legacy_config"
    fi
    [[ -f "$source_config" && ! -L "$source_config" ]] || return 1
    mkdir -p "$check_dir" && install -m 600 "$source_config" "$check_dir/config.json" &&
      "$binary" check-config --config "$check_dir/config.json" --json >/dev/null 2>&1
  }

  # 任一步骤失败都恢复安装前的二进制和 unit；首次安装失败则停用残留服务。
  rollback_on_error() {
    local status="${1:-$?}"
    trap - ERR INT TERM
    trap '' INT TERM
    if [[ "$transaction_started" == "1" && "$completed" != "1" ]]; then
      echo "安装未通过就绪检查，正在恢复安装前版本..." >&2
      local restore_failed=0
      if path_exists "$destination_service"; then
        # Disable while systemd can still resolve the newly installed unit.
        if [[ "$had_service" == 0 || "$was_enabled" == 0 ]]; then
          systemctl --user disable "$SERVICE_NAME" >/dev/null 2>&1 || restore_failed=1
        fi
        systemctl --user stop "$SERVICE_NAME" >/dev/null 2>&1 || restore_failed=1
      fi
      local index path
      if [[ "$restore_failed" == 0 ]]; then
        for index in "${!transaction_paths[@]}"; do
          path="${transaction_paths[$index]}"
          if [[ -f "$work_dir/before-$index" ]]; then
            install -m "${transaction_modes[$index]}" "$work_dir/before-$index" "${path}.restore.$$" \
              && mv -f "${path}.restore.$$" "$path" || restore_failed=1
          else
            rm -f -- "$path" || restore_failed=1
          fi
        done
        systemctl --user daemon-reload >/dev/null 2>&1 || restore_failed=1
      fi
      if [[ "$restore_failed" == 1 ]]; then
        systemctl --user disable "$SERVICE_NAME" >/dev/null 2>&1 || true
        trap - EXIT
        echo "自动恢复未完成。已保留配置、Token 和安装前文件：$work_dir" >&2
        exit "$status"
      fi
      if [[ "$had_service" == 1 ]]; then
        if ! check_saved_config "$destination_binary"; then
          systemctl --user disable "$SERVICE_NAME" || echo '禁用服务失败，请检查 systemd 状态。' >&2
          echo '配置恢复需要人工处理。已保留配置、Token 和回滚备份，请使用兼容版本重试。' >&2
        else
          if [[ "$was_enabled" == 1 ]]; then
            systemctl --user enable "$SERVICE_NAME" || echo '恢复登录自启失败，请检查 systemd 状态。' >&2
          fi
          if [[ "$was_active" == 1 ]] && ! "$destination_binary" restart --no-pair --wait 60s >/dev/null 2>&1; then
            systemctl --user stop "$SERVICE_NAME" || echo '停止服务失败，请检查 systemd 状态。' >&2
            systemctl --user disable "$SERVICE_NAME" || echo '禁用服务失败，请检查 systemd 状态。' >&2
            echo '恢复的后台服务未就绪。已保留配置、Token 和回滚备份。' >&2
          fi
        fi
      fi
    fi
    cleanup
    exit "$status"
  }
  trap cleanup EXIT
  trap rollback_on_error ERR
  trap 'rollback_on_error 130' INT
  trap 'rollback_on_error 143' TERM

  if [[ "$mode" == rollback ]]; then
    # 历史版本可能没有 preflight；先使用候选旧版本读取配置副本。
    if ! check_saved_config "$source_binary"; then
      fail '回滚版本无法读取配置。请保留配置和 Token，使用兼容的完整 Release 重新安装。'
    fi
  else
    local smoke="$work_dir/preflight"
    mkdir -m 700 "$smoke"
    if ! env -i HOME="$smoke" PATH=/usr/bin:/bin TMPDIR="$smoke" XDG_CONFIG_HOME="$smoke" \
      XDG_DATA_HOME="$smoke" XDG_CACHE_HOME="$smoke" XDG_STATE_HOME="$smoke" \
      "$source_binary" preflight --stage setup --json --installer-smoke \
      --config "$smoke/config.json" --scan-root "$smoke" --browse-root "$smoke" \
      >"$work_dir/preflight.json" 2>"$work_dir/preflight.stderr" || [[ ! -s "$work_dir/preflight.json" ]]; then
      print_bounded_redacted_lines "$(<"$work_dir/preflight.stderr")" 12 '（无预检诊断）' >&2
      fail '安装包隔离预检失败；请检查归档与暂存目录。'
    fi
  fi

  mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"
  install -m 755 "$source_binary" "$work_dir/agentd.source"
  install -m 644 "$source_service" "$work_dir/service.source"
  if [[ "$source_has_tailcat" == "1" ]]; then
    install -m 755 "$source_tailcat" "$work_dir/tailcat.source"
  fi
  local index path
  for index in "${!transaction_paths[@]}"; do
    path="${transaction_paths[$index]}"
    if path_exists "$path" && [[ ! -f "$path" || -L "$path" ]]; then
      fail '安装文件不是普通文件。请先检查现有安装，已保留现场。'
    fi
    if [[ -f "$path" ]]; then
      install -m "${transaction_modes[$index]}" "$path" "$work_dir/before-$index"
    fi
  done
  if [[ -f "$destination_tailcat" ]]; then
    had_tailcat="1"
    install -m 755 "$destination_tailcat" "$work_dir/tailcat.before"
  fi

  if [[ -f "$destination_binary" ]]; then
    had_binary="1"
    install -m 755 "$destination_binary" "$work_dir/agentd.before"
  fi
  if [[ -f "$destination_service" ]]; then
    had_service="1"
    install -m 644 "$destination_service" "$work_dir/service.before"
  fi
  if systemctl --user is-enabled --quiet "$SERVICE_NAME" 2>/dev/null; then
    was_enabled="1"
  fi
  if systemctl --user is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    was_active="1"
  fi

  if ! path_exists "$config_path" && ! path_exists "$legacy_config"; then
    # A leftover installation or independent credential is not a new host.
    local previous
    for previous in "${transaction_paths[@]}" "$installed_helper" "$config_dir/deepseek.token" \
      "$config_dir/tailcat" "$config_dir"/app-server-ws-token*; do
      if path_exists "$previous"; then
        fail '已有安装缺少配置。请从本机备份恢复原设备身份。'
      fi
    done
    [[ "$mode" == install ]] || fail '缺少原配置。请先恢复原设备身份。'
    fresh_install=1
  fi

  transaction_started="1"
  if [[ "$had_binary" == "1" ]]; then
    install -m 755 "$work_dir/agentd.before" "${previous_binary}.new.$$"
    mv -f "${previous_binary}.new.$$" "$previous_binary"
  fi
  if [[ "$had_binary" == "1" && "$had_tailcat" == "1" ]]; then
    install -m 755 "$work_dir/tailcat.before" "${previous_tailcat}.new.$$"
    mv -f "${previous_tailcat}.new.$$" "$previous_tailcat"
    rm -f "$previous_tailcat_absent"
  elif [[ "$had_binary" == "1" ]]; then
    # 明确记录旧安装没有 Tailcat；不能把缺失/损坏的备份误当成旧版本。
    : > "${previous_tailcat_absent}.new.$$"
    mv -f "${previous_tailcat_absent}.new.$$" "$previous_tailcat_absent"
    rm -f "$previous_tailcat"
  fi
  if [[ "$had_service" == "1" ]]; then
    install -m 644 "$work_dir/service.before" "${previous_service}.new.$$"
    mv -f "${previous_service}.new.$$" "$previous_service"
  fi

  install -m 755 "$work_dir/agentd.source" "${destination_binary}.new.$$"
  [[ "$("${destination_binary}.new.$$" version)" == "$source_version" ]] \
    || fail "暂存二进制版本校验失败。"
  mv -f "${destination_binary}.new.$$" "$destination_binary"
  if [[ "$source_has_tailcat" == "1" ]]; then
    install -m 755 "$work_dir/tailcat.source" "${destination_tailcat}.new.$$"
    [[ "$("${destination_tailcat}.new.$$" version)" == "$source_version" ]] \
      || fail "暂存 Tailcat 辅助程序版本校验失败。"
    mv -f "${destination_tailcat}.new.$$" "$destination_tailcat"
  else
    rm -f "$destination_tailcat"
  fi
  install -m 644 "$work_dir/service.source" "${destination_service}.new.$$"
  mv -f "${destination_service}.new.$$" "$destination_service"

  if [[ "$fresh_install" == 1 ]]; then
    mkdir -p "$HOME/code"
    "$destination_binary" setup --no-pair --json ${setup_transport_args[@]+"${setup_transport_args[@]}"} >/dev/null
  fi

  systemctl --user daemon-reload
  systemctl --user enable "$SERVICE_NAME"
  local action=start
  [[ "$was_active" == 0 ]] || action=restart
  # agentd 确认 systemd 归属，再在同一连接上验证凭据、readyz 与版本。
  local diagnostics
  # Older rollback targets support the human-readable --no-pair receipt.
  if ! "$destination_binary" "$action" --no-pair --wait 60s >"$work_dir/service.receipt" 2>"$work_dir/service.stderr"; then
    diagnostics="$("$destination_binary" status --json 2>>"$work_dir/service.stderr" || true)"
    print_readiness_diagnostics "$diagnostics" "$(<"$work_dir/service.stderr")" >&2
    fail '核心服务未通过就绪检查。配置和 Token 已保留。'
  fi
  completed=1

  mkdir -p "$HOME/.local/share/mimi-remote"
  if [[ ! -f "$installed_helper" ]] || ! cmp -s "${BASH_SOURCE[0]}" "$installed_helper"; then
    if ! install -m 755 "${BASH_SOURCE[0]}" "$installed_helper"; then
      echo "警告：服务已就绪，但没有保存回滚脚本；请保留当前 Release 解压目录。" >&2
    fi
  fi
  trap - ERR INT TERM
  cleanup
  trap - EXIT
  if ! manage_linux_tray "$mode"; then
    echo "警告：agentd 已完成 ${mode}，托盘更新未完成；请运行 Release 包的 scripts/install-linux-tray.sh 重试。" >&2
  fi
  echo "Mimi Remote Linux ${mode} 完成：agentd ${source_version}。"
  if [[ "$source_has_tailcat" == "0" ]]; then
    echo "已恢复未包含 Tailcat 的旧安装；内置连接不可用，请升级到包含辅助程序的完整 Linux Release。"
  fi
  echo "配置：$config_path"
  echo "服务：systemctl --user status $SERVICE_NAME"
  echo "回滚：bash $installed_helper rollback"
  print_path_hint "$HOME/.local/bin"
  echo "状态：\"$destination_binary\" status"
  echo "日志：\"$destination_binary\" logs -n 200"
  echo "重启：\"$destination_binary\" restart"
  local pairing_hint=""
  if pairing_hint="$("$destination_binary" status --pairing 2>/dev/null)" && [[ -n "$pairing_hint" ]]; then
    printf '%s\n' "$pairing_hint"
  else
    echo "配对需要：至少一个可用助手（Codex 已安装并登录）+ 同一局域网或 Tailscale（联网时也可用 Tailcat）。检查：agentd status"
  fi

  if [[ "$request_pair" == 1 ]]; then
    echo
    echo "服务已就绪，请用移动端扫描下面的配对二维码："
    # 配对属于安装后的交互交接；根据 status --pairing 选择当前可用传输（直连或 Tailcat），
    # 失败只给出对应的绝对路径重试命令，不能回滚已提交事务。
    local pair_args=(pair --qr-only)
    local pair_retry_display="\"$destination_binary\" pair --qr-only"
    if [[ "$pairing_hint" == "配对：可用，运行 "*"tailcat pair --qr-only"* ]]; then
      pair_args=(tailcat pair --qr-only)
      pair_retry_display="\"$destination_binary\" tailcat pair --qr-only"
    fi
    if ! "$destination_binary" "${pair_args[@]}"; then
      echo "警告：服务已安装并就绪，但暂时无法生成配对信息。请重试：${pair_retry_display}" >&2
    fi
  fi
}

main "$@"
