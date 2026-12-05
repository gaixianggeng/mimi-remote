#!/usr/bin/env bash
set -euo pipefail

# 把原先只写在 Agent 文档里的可机检约定收敛成门禁。每条失败信息直接给出替代做法，
# 文档里不再重复这些规则。缺少对应文件时跳过该项，便于在最小测试仓库中运行。

ROOT_DIR="${AGENT_RULES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT_DIR"

failures=0
fail() {
  printf 'Agent 约定检查失败：%s\n' "$1" >&2
  failures=$((failures + 1))
}

# 1. XcodeBuildMCP 只固定工程、Scheme、Debug 和 bundle ID；设备与 DerivedData 由 ios-dev.sh 每次解析。
mcp_config=.xcodebuildmcp/config.yaml
if [[ -f "$mcp_config" ]]; then
  if forbidden="$(grep -nE '^[[:space:]]*(deviceId|simulatorId|simulatorName|derivedDataPath)[[:space:]]*:' "$mcp_config")"; then
    fail "${mcp_config} 不得持久化设备或 DerivedData（${forbidden//$'\n'/; }）。请在会话里用 bash ./scripts/ios-dev.sh test-destination 与 test-derived-data-path 的结果设置 session defaults。"
  fi
  grep -qE '^[[:space:]]*scheme:[[:space:]]*MimiRemote[[:space:]]*$' "$mcp_config" \
    || fail "${mcp_config} 的 scheme 必须是 MimiRemote，与 scripts/ios-dev.sh 一致。"
  grep -qE '^[[:space:]]*configuration:[[:space:]]*Debug[[:space:]]*$' "$mcp_config" \
    || fail "${mcp_config} 的 configuration 必须是 Debug，与 scripts/ios-dev.sh 一致。"
fi

# 2. 真机 UDID 不进仓库；显式目标只通过本机环境变量 IOS_DEVICE_ID 传入。
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if udid_matches="$(git grep -I -l -E '(^|[^0-9A-Fa-f])0000[0-9]{4}-[0-9A-Fa-f]{16}([^0-9A-Fa-f]|$)' -- . 2>/dev/null)"; then
    fail "以下文件包含疑似真机 UDID：${udid_matches//$'\n'/, }。请改用占位符，真实目标通过 IOS_DEVICE_ID 环境变量传入。"
  fi
fi

# 3. 源码行数例外只能是带原因的精确文件，且文件仍然存在。
size_script=scripts/check-source-size.sh
if [[ -f "$size_script" ]]; then
  exceptions="$(awk '
    /^exception_reason\(\)/ { inside = 1; next }
    inside && /^}/ { inside = 0 }
    inside && /^    [^ ].*\)$/ { label = $0; sub(/^    /, "", label); sub(/\)$/, "", label); pending = label; next }
    inside && pending != "" && /printf/ {
      reason = $0; sub(/.*printf .%s. /, "", reason); gsub(/\x27/, "", reason)
      print pending "\t" reason; pending = ""
    }
  ' "$size_script")"
  while IFS=$'\t' read -r label reason; do
    [[ -n "$label" ]] || continue
    [[ "$label" == '*' ]] && continue
    if [[ "$label" == *[\*\?\[\|]* || "$label" == */ ]]; then
      fail "${size_script} 的例外 ${label} 不是精确文件路径。请按职责拆分文件，或只为单个文件加例外。"
      continue
    fi
    [[ -n "${reason// /}" ]] || fail "${size_script} 的例外 ${label} 缺少原因和拆分方向。"
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git ls-files --error-unmatch -- "$label" >/dev/null 2>&1; then
      fail "${size_script} 的例外 ${label} 指向不存在的文件，请删除过期例外。"
    fi
  done <<<"$exceptions"
fi

# 4. Agent 文档里的相对链接必须指向仓库内存在的文件。
agent_docs=()
[[ -f AGENTS.md ]] && agent_docs+=(AGENTS.md)
if [[ -d docs/operations/agent-guides ]]; then
  while IFS= read -r doc; do agent_docs+=("$doc"); done < <(find docs/operations/agent-guides -name '*.md' | sort)
fi
for doc in "${agent_docs[@]+"${agent_docs[@]}"}"; do
  doc_dir="$(dirname "$doc")"
  while IFS= read -r target; do
    target="${target%%#*}"
    [[ -n "$target" ]] || continue
    case "$target" in http://*|https://*|mailto:*) continue ;; esac
    [[ -e "$doc_dir/$target" ]] || fail "${doc} 链接到不存在的 ${target}。"
  done < <(grep -oE '\]\([^)]+\)' "$doc" | sed -E 's/^\]\(//; s/\)$//')
done

# 5. 本地构建脚本的 DerivedData 走仓库外共享缓存；确需例外时在脚本里写明原因。
while IFS= read -r script; do
  case "$script" in scripts/test-*|scripts/testdata/*) continue ;; esac
  grep -q -- '-derivedDataPath' "$script" || continue
  grep -qE 'development-cache-path\.sh|development-cache 例外：.+' "$script" && continue
  fail "${script} 传入 -derivedDataPath 但没有使用 bash ./scripts/development-cache-path.sh <组件>。确需独立目录时在脚本中加注释“development-cache 例外：<原因>”。"
done < <(find scripts -type f \( -name '*.sh' -o -name '*.rb' -o -name '*.py' \) | sort)

if (( failures > 0 )); then
  exit 1
fi
echo "Agent 约定检查通过。"
