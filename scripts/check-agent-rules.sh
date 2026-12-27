#!/usr/bin/env bash
set -euo pipefail

# 缺少对应文件时跳过该项，便于在最小测试仓库中运行。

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
  if mcp_findings="$(ruby -rpsych - "$mcp_config" 2>/dev/null <<'RUBY'
path = ARGV.fetch(0)

def fields(node, name)
  return [] unless node.is_a?(Psych::Nodes::Mapping)

  node.children.each_slice(2).select do |key, _|
    key.is_a?(Psych::Nodes::Scalar) && key.value == name
  end
end

report = ->(field, node) { puts "#{path}:#{node.start_line + 1}:#{node.start_column + 1}: #{field}" }
begin
  tree = Psych.parse_stream(File.read(path))
rescue Psych::SyntaxError => error
  puts "#{path}:#{error.line}:#{error.column}: YAML"
  exit
end

# 在语法树上检查键，保留行列号，也覆盖合并用的锚点和重复键。
forbidden = %w[deviceId simulatorId simulatorName derivedDataPath]
tree.each do |node|
  forbidden.each { |name| fields(node, name).each { |key, _| report.call(name, key) } }
end

root = tree.children.first&.root
defaults = fields(root, "sessionDefaults")
if tree.children.size != 1 || defaults.size != 1 || !defaults.first.last.is_a?(Psych::Nodes::Mapping)
  report.call("sessionDefaults", defaults.last&.first || root || tree)
  exit
end

defaults_key, defaults_map = defaults.first
{ "scheme" => "MimiRemote", "configuration" => "Debug" }.each do |name, expected|
  entries = fields(defaults_map, name)
  if entries.empty?
    report.call("sessionDefaults.#{name}", defaults_key)
  else
    entries.each do |key, value|
      unless entries.size == 1 && value.is_a?(Psych::Nodes::Scalar) && value.value == expected
        report.call("sessionDefaults.#{name}", key)
      end
    end
  end
end
RUBY
  )"; then
    while IFS= read -r finding; do
      [[ -z "$finding" ]] || fail "$finding"
    done <<<"$mcp_findings"
  else
    fail "无法校验 ${mcp_config} 的 YAML。"
  fi
fi

# 2. 真机格式可直接识别；Simulator 使用通用 UUID，须结合设备字段、路径或列表格式判断。
in_git=false
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  in_git=true
  if udid_findings="$(ruby -ropen3 2>/dev/null <<'RUBY'
physical = '0000[0-9]{4}-[0-9A-Fa-f]{16}'
simulator = '[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}'
pattern = "(#{physical}|#{simulator})"
paths, status = Open3.capture2("git", "grep", "--untracked", "-IlzE", pattern, "--", ".")
exit 1 unless status.success? || status.exitstatus == 1

udid = /(?<![0-9a-f])#{pattern}(?![0-9a-f])/i
device_context = /
  (?:\b(?:[a-z0-9]+_)*(?:udid|(?:simulator|device)_?(?:id|udid))["']?\s*[:=]\s*["']? |
    CoreSimulator\/Devices\/ |
    (?:^|\s)-destination\s+["']?id\s*=\s*["']? |
    \bsimctl\s+(?:boot|shutdown|bootstatus|install|launch)\s+["']? |
    \bplatform\s*[:=]\s*iOS\b.*\bid\s*[:=]\s*["']?)\z
/ix
placeholder = /\A(?:(?:00000000-0000-0000-0000|12345678-1234-1234-1234)-[0-9a-f]+|(.)\1{7}-(.)\2{3}-(.)\3{3}-(.)\4{3}-(.)\5{11})\z/i
sample_ids = %w[123e4567-e89b-12d3-a456-426614174000 12345678-1234-5678-9abc-def012345678 01234567-89ab-cdef-0123-456789abcdef]

paths.split("\0").sort.uniq.each do |path|
  fixture = path.split("/").include?("testdata")
  File.foreach(path, encoding: "BINARY").with_index(1) do |line, number|
    match = line.to_enum(:scan, udid).any? do
      id = Regexp.last_match
      next true if id[0].match?(/\A#{physical}\z/i)
      # 明确的测试数据允许模拟日志，普通 CI 脚本仍需检查实际设备字段。
      next false if fixture || id[0].match?(placeholder) || sample_ids.include?(id[0].downcase)

      id.pre_match.match?(device_context) || id.post_match.match?(/\A\)\s+\((?:Booted|Shutdown)\)/i)
    end
    next unless match

    puts "#{path.gsub(udid, '<UDID>')}:#{number}"
    break
  end
end
RUBY
  )"; then
    if [[ -n "$udid_findings" ]]; then
      fail "以下位置包含疑似真机 UDID 或 Simulator UDID：${udid_findings//$'\n'/, }。请改用占位符，并在本机解析目标。"
    fi
  else
    fail "无法扫描仓库中的设备 UDID。"
  fi
fi

# 3. 源码行数例外只能是带原因的精确文件，且文件仍然存在。
size_script=scripts/check-source-size.sh
if [[ -f "$size_script" ]]; then
  exceptions="$(awk '
    function finish_branch() {
      # 默认分支只允许拒绝例外，不能借通配符授予例外。
      if (label != "" && !(label == "*" && body ~ /^[[:space:]]*return[[:space:]]+1[[:space:]]*$/))
        print label "\t" reason
      label = body = reason = ""
    }
    {
      line = $0
      if (sub(/^[[:space:]]*(function[[:space:]]+)?exception_reason[[:space:]]*\([[:space:]]*\)[[:space:]]*\{?/, "", line))
        inside = 1
      if (!inside) next
      if (line ~ /^[[:space:]]*}/) { inside = 0; next }
      if (sub(/^[[:space:]]*case[[:space:]]+[^[:space:]]+[[:space:]]*/, "", line))
        in_case = 1
      if (!in_case) next
      sub(/^[[:space:]]*in([[:space:]]+|$)/, "", line)
      while (line !~ /^[[:space:]]*(#|$)/) {
        if (line ~ /^[[:space:]]*esac([[:space:];}]|$)/) {
          finish_branch()
          in_case = 0
          break
        }
        if (label == "" && match(line, /^[[:space:]]*\(?[^)]+\)/)) {
          label = substr(line, 1, RLENGTH - 1)
          sub(/^[[:space:]]*\(?[[:space:]]*/, "", label)
          sub(/[[:space:]]*$/, "", label)
          line = substr(line, RLENGTH + 1)
        }
        if (label == "") break
        rest = ""
        ends_branch = match(line, /(;;&|;;|;&)/)
        if (ends_branch) {
          rest = substr(line, RSTART + RLENGTH)
          line = substr(line, 1, RSTART - 1)
        }
        body = body " " line
        if (match(line, /(^|[[:space:]])printf[[:space:]]+[\047"]%s[\047"][[:space:]]*/)) {
          reason = substr(line, RSTART + RLENGTH)
          gsub(/[\047"]/, "", reason)
        }
        if (ends_branch) finish_branch()
        line = rest
      }
    }
  ' "$size_script")"
  while IFS=$'\t' read -r label reason; do
    [[ -n "$label" ]] || continue
    if [[ "$label" == *[\*\?\[\|]* || "$label" == */ ]]; then
      fail "${size_script} 的例外 ${label} 不是精确文件路径。请按职责拆分文件，或只为单个文件加例外。"
      continue
    fi
    case "$label" in \"*\"|\'*\') label="${label:1:${#label}-2}" ;; esac
    [[ -n "${reason//[[:space:]]/}" ]] || fail "${size_script} 的例外 ${label} 缺少原因和拆分方向。"
    if [[ ! -f "$label" ]] || { $in_git && ! git ls-files --error-unmatch -- ":(literal)$label" >/dev/null 2>&1; }; then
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
if [[ -d .agents/skills ]]; then
  while IFS= read -r doc; do agent_docs+=("$doc"); done < <(find .agents/skills -name '*.md' | sort)
fi
for doc in "${agent_docs[@]+"${agent_docs[@]}"}"; do
  doc_dir="$(dirname "$doc")"
  while IFS= read -r target; do
    target="${target#<}"
    target="${target%>}"
    target="${target%%#*}"
    [[ -n "$target" ]] || continue
    case "$target" in http://*|https://*|mailto:*) continue ;; esac
    [[ -e "$doc_dir/$target" ]] || fail "${doc} 链接到不存在的 ${target}。"
  done < <(
    grep -oE '\]\([^)]+\)' "$doc" | sed -E 's/^\]\(//; s/\)$//'
    sed -nE 's/^ {0,3}\[[^]]+\]:[[:blank:]]*(<[^>]+>|[^[:space:]]+).*/\1/p' "$doc"
  )
done

# 5. 本地构建脚本的 DerivedData 走仓库外共享缓存；确需例外时在脚本里写明原因。
scan_derived_data_paths() {
  ruby -ropen3 - "$1" 2>/dev/null <<'RUBY'
option = /(?<![\w-])-derivedDataPath(?![\w-])/
if ARGV.fetch(0) == "true"
  matches, status = Open3.capture2("git", "grep", "--untracked", "-IlzF", "--", "-derivedDataPath", "--", ".")
  exit 1 unless status.success? || status.exitstatus == 1
  paths = matches.split("\0")
else
  paths = Dir.glob("**/*", File::FNM_DOTMATCH).select { |path| File.file?(path) }
end

helper = %r{(?:\./|\$(?:[A-Za-z_]\w*|\{[A-Za-z_]\w*\})/)?scripts/development-cache-path\.sh}
output = /\$\(\s*(?:bash[ \t]+)?(?:"#{helper}"|'#{helper}'|#{helper})[ \t]+[^();\x60|&<>#\r\n]+\s*\)/
variable = /\$(?:\{(?<name>[A-Za-z_]\w*)\}|(?<name>[A-Za-z_]\w*))/
value = /\G(?<quote>"?)(?:#{output}|#{variable})(?:\/[A-Za-z0-9_.\/-]+)?\k<quote>/
tokens = /
  (?<comment>^[ \t]*\#[^\n]*) |
  (?:^|(?<=;))[ \t]*(?:(?:local|export|readonly|declare|typeset)[ \t]+)?(?<assignment>[A-Za-z_]\w*)= |
  (?<option>#{option})
/x

paths.sort.uniq.each do |path|
  next if path == "scripts/check-agent-rules.sh" || path.start_with?("scripts/test-") || path.split("/").include?("testdata")
  next if File.symlink?(path)

  source = File.read(path, encoding: "UTF-8").scrub
  next unless source.match?(option)
  shebang = source.lines.first.to_s
  shell = path.match?(/\.(?:sh|bash|zsh|ksh)\z/) || shebang.match?(/\A\#!.*[\/\s](?:ba|da|z|k)?sh(?:\s|$)/)
  next unless shell || path.match?(/\.(?:rb|py)\z/) || shebang.match?(/\A\#!.*[\/\s](?:ruby|python[23]?)(?:\s|$)/)
  next if source.match?(/^[ \t]*#[ \t]*development-cache 例外：[ \t]*\S/)

  # 只认直接命令替换和此前从其派生的 Shell 变量。跨函数或进程传值时用注释声明原因。
  source = source.gsub(/\\\r?\n/, " ")
  cache_variables = {}
  invalid = source.to_enum(:scan, tokens).any? do
    token = Regexp.last_match
    next false if token[:comment]

    if token[:assignment]
      path_value = value.match(source, token.end(0))
      cache_variables[token[:assignment]] = shell && path_value &&
        source.match?(/\G[ \t]*(?:[;\r\n]|[ \t]#|\z)/, path_value.end(0)) &&
        (!path_value[:name] || cache_variables[path_value[:name]])
      next false
    end

    separator = source.match(/\G["']?\s+/, token.end(0))
    path_value = separator && value.match(source, separator.end(0))
    next true unless shell && path_value && source.match?(/\G(?:[\s;)]|\z)/, path_value.end(0))

    name = path_value[:name]
    name && !cache_variables[name]
  end
  puts path if invalid
end
RUBY
}

if derived_data_findings="$(scan_derived_data_paths "$in_git")"; then
  while IFS= read -r script; do
    [[ -n "$script" ]] || continue
    fail "${script} 传入 -derivedDataPath 但没有使用 bash ./scripts/development-cache-path.sh <组件> 的输出。其他合法来源须在脚本中加注释“development-cache 例外：<原因>”。"
  done <<<"$derived_data_findings"
else
  fail "无法校验构建脚本的 DerivedData 路径。"
fi

if (( failures > 0 )); then
  exit 1
fi
echo "Agent 约定检查通过。"
