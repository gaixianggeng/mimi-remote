#!/usr/bin/env bash
set -euo pipefail

# CI checkout 的同一份 Git 树，不能使用分支名或触发事件代替实际输入。
# 分开计算，任何缺失的输入都应使步骤失败。框架复用仍须通过构建脚本的指纹校验。
tailcat_tree="$(git rev-parse --verify 'HEAD:experiments/tailcat')"
builder="$(git rev-parse --verify 'HEAD:scripts/build-tailcat-mobile.sh')"
resolved="$(git rev-parse --verify 'HEAD:ios/MimiRemote/MimiRemote.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')"
printf 'tailcat_source=%s-%s\nspm=%s\n' "$tailcat_tree" "$builder" "$resolved" >> "$GITHUB_OUTPUT"
