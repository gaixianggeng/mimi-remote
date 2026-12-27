#!/usr/bin/env bash
# Antigravity ACP 适配器检查：按锁文件安装依赖、类型检查、运行测试。本地分层验证与 CI 共用。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE_DIR="$ROOT_DIR/bridges/agy-acp"
REQUIRED_BUN="$(tr -d '[:space:]' < "$PACKAGE_DIR/.bun-version")"

if [[ $# -gt 1 || ( $# -eq 1 && $1 != --adapter-only ) ]]; then
  echo "用法：bash ./scripts/check-agy-acp-adapter.sh [--adapter-only]" >&2
  exit 2
fi

if ! command -v bun >/dev/null 2>&1; then
  echo "缺少 bun ${REQUIRED_BUN}，安装方式见 https://bun.sh/docs/installation" >&2
  exit 127
fi
actual_bun="$(bun --version)"
if [[ "$actual_bun" != "$REQUIRED_BUN" ]]; then
  echo "提示：本机 bun ${actual_bun} 与固定版本 ${REQUIRED_BUN} 不同，结果以 CI 为准。" >&2
fi

cd "$PACKAGE_DIR"
bun install --frozen-lockfile --omit optional
./node_modules/.bin/tsc --noEmit
bun test
# 联合检查时，Claude SDK 入口已在同一轮运行共享测试。
if [[ $# -eq 0 ]]; then
  bun test ../appserver-kit/test
fi
