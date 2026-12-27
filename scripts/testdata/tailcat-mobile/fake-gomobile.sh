#!/usr/bin/env bash
set -euo pipefail

command_name="${1:-}"
[[ -n "${TAILCAT_TEST_GOMOBILE_LOG:-}" ]] \
  && printf '%s\n' "$command_name" >> "$TAILCAT_TEST_GOMOBILE_LOG"

case "$command_name" in
  init)
    echo "iOS bind 不应执行会安装 latest 的 gomobile init" >&2
    exit 66
    ;;
  bind)
    if [[ -n "${TAILCAT_TEST_BIND_STARTED:-}" ]]; then
      touch "$TAILCAT_TEST_BIND_STARTED"
      for attempt in {1..400}; do
        [[ -f "$TAILCAT_TEST_BIND_RELEASE" ]] && break
        sleep 0.05
      done
      [[ -f "$TAILCAT_TEST_BIND_RELEASE" ]] || exit 67
    fi
    if [[ -n "${TAILCAT_TEST_EXPECTED_VERSION:-}" ]]; then
      tool_bin="$(dirname "$0")"
      for tool in gomobile gobind; do
        [[ "$(cat "$tool_bin/$tool.version")" == "$TAILCAT_TEST_EXPECTED_VERSION" ]] || {
          echo "bind 使用了其他 Worktree 的 $tool 版本" >&2
          exit 68
        }
      done
    fi
    command -v gobind >/dev/null 2>&1 || {
      echo "gobind was not found" >&2
      exit 65
    }
    exit_code="${TAILCAT_TEST_BIND_EXIT_CODE:-0}"
    [[ "$exit_code" == "0" ]] || exit "$exit_code"
    shift
    output=""
    while [[ "$#" -gt 0 ]]; do
      if [[ "$1" == "-o" ]]; then
        output="$2"
        break
      fi
      shift
    done
    [[ -n "$output" ]] || exit 64
    mkdir -p "$output"
    echo plist > "$output/Info.plist"
    for slice in ios-arm64 ios-arm64_x86_64-simulator; do
      framework="$output/$slice/TailcatMobile.framework"
      mkdir -p "$framework/Headers"
      printf 'void TailcatmobileStartProxy(void);\n' > "$framework/Headers/TailcatMobile.h"
      printf 'fake binary\n' > "$framework/TailcatMobile"
    done
    ;;
  *)
    exit 64
    ;;
esac
