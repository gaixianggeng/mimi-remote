#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# 文档 lane 只执行已有的确定性静态门禁，不启动语言构建、Simulator 或真机。
# 三项分别覆盖安装/发布命令、App Store 文案与 Nightly/Release 编排约束。
bash ./scripts/check-packaging.sh
bash ./scripts/check-app-store-metadata.sh
bash ./scripts/check-nightly-release.sh --check

# 官网静态条款/隐私页断言：确保备案域名目标页完整、无第三方静态依赖且与首页/sitemap 一致。
python3 - <<'PY'
from pathlib import Path
import re
import sys

icp = "苏ICP备2026066024号-2A"
beian_url = "https://beian.miit.gov.cn/"
errors = []

for slug in ("terms", "privacy"):
    page = Path(f"web/{slug}/index.html")
    if not page.is_file():
        errors.append(f"缺少官网法律页：{page}")
        continue
    html = page.read_text(encoding="utf-8")
    canonical = f'<link rel="canonical" href="https://remote.code89757.com/{slug}" />'
    for needle in (icp, beian_url, canonical, 'data-lang-panel="zh"', 'data-lang-panel="en"'):
        if needle not in html:
            errors.append(f"{page} 缺少必需内容：{needle}")
    if re.search(r'<script[^>]+src=["\']https?://', html, re.IGNORECASE):
        errors.append(f"{page} 不得引用外部脚本")
    if re.search(r'<link[^>]+rel=["\']stylesheet["\'][^>]+href=["\']https?://', html, re.IGNORECASE):
        errors.append(f"{page} 不得引用外部样式表")

index_html = Path("web/index.html").read_text(encoding="utf-8")
for needle in ('href="/privacy"', 'href="/terms"', icp, beian_url):
    if needle not in index_html:
        errors.append(f"web/index.html 页脚缺少：{needle}")

sitemap = Path("web/sitemap.xml").read_text(encoding="utf-8")
for slug in ("terms", "privacy"):
    expected_loc = f"<loc>https://remote.code89757.com/{slug}</loc>"
    if expected_loc not in sitemap:
        errors.append(f"web/sitemap.xml 缺少：{expected_loc}")

if errors:
    print("官网法律页静态门禁失败：", file=sys.stderr)
    for err in errors:
        print(f"- {err}", file=sys.stderr)
    raise SystemExit(1)
PY

echo "文档静态门禁通过：安装、App Store 与 Nightly/Release 说明保持一致。"
