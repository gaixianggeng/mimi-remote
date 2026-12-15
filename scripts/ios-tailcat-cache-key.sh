#!/usr/bin/env bash
# 为 Tailcat XCFramework 缓存生成内容指纹。
# 不用 Actions hashFiles 的宽 glob：大仓库上偶发超过 120s 会导致模板校验失败。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

{
  cat \
    experiments/tailcat/go.mod \
    experiments/tailcat/go.sum \
    scripts/build-tailcat-mobile.sh
  find experiments/tailcat -type f \( -name '*.go' -o -name '*.c' -o -name '*.h' -o -name '*.m' \) \
    | LC_ALL=C sort \
    | while IFS= read -r path; do
        shasum -a 256 "$path"
      done
} | shasum -a 256 | awk '{ print $1 }'
