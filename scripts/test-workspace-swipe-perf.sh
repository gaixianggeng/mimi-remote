#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# PR-1 工作区横滑性能观测定向入口（复用 ios-dev.sh 的固定 M5 模拟器与原子设备租约）。
# 用法：
#   bash ./scripts/test-workspace-swipe-perf.sh              # 跑单测 + 全部 UI 性能基线用例
#   bash ./scripts/test-workspace-swipe-perf.sh unit         # 仅跑 WorkspaceSwipePerfDiagnosticsTests 与 WorkspaceSwipePerfAttributionTests
#   bash ./scripts/test-workspace-swipe-perf.sh ui [args...] # 仅跑 WorkspaceSwipePerformanceUITests（可追加 -only-testing 等）

mode="${1:-all}"
if [[ $# -gt 0 ]]; then
  shift
fi

run_unit() {
  echo "==> PR-1 观测基线单元测试（MimiRemote / iPad Pro 13-inch (M5)）"
  bash "$ROOT_DIR/scripts/ios-dev.sh" test \
    -quiet \
    -testLanguage zh-Hans \
    -testRegion CN \
    -only-testing:MimiRemoteTests/WorkspaceSwipePerfDiagnosticsTests \
    -only-testing:MimiRemoteTests/WorkspaceSwipePerfAttributionTests \
    "$@"
}

run_ui() {
  echo "==> PR-1 工作区横滑 UI 性能测试（MimiRemotePhysicalUITests / iPad Pro 13-inch (M5)）"
  if [[ $# -eq 0 ]]; then
    SCHEME=MimiRemotePhysicalUITests bash "$ROOT_DIR/scripts/ios-dev.sh" test \
      -quiet \
      -testLanguage zh-Hans \
      -testRegion CN \
      -only-testing:MimiRemoteUITests/WorkspaceSwipePerformanceUITests
  else
    SCHEME=MimiRemotePhysicalUITests bash "$ROOT_DIR/scripts/ios-dev.sh" test \
      -quiet \
      -testLanguage zh-Hans \
      -testRegion CN \
      "$@"
  fi
}

case "$mode" in
  unit)
    run_unit "$@"
    ;;
  ui)
    run_ui "$@"
    ;;
  all)
    run_unit
    run_ui "$@"
    ;;
  *)
    echo "未知模式：$mode（可选：all | unit | ui）" >&2
    exit 2
    ;;
esac
