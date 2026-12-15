#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# 文档 lane 只执行已有的确定性静态门禁，不启动语言构建、Simulator 或真机。
# 三项分别覆盖安装/发布命令、App Store 文案与 Nightly/Release 编排约束。
bash ./scripts/check-packaging.sh
bash ./scripts/check-app-store-metadata.sh
bash ./scripts/check-nightly-release.sh --check
bash ./scripts/test-check-agent-rules.sh

# 官网静态条款/隐私页断言：用 HTMLParser 校验，避免受属性顺序影响，并拦截 // 协议相对外链。
python3 - <<'PY'
from html.parser import HTMLParser
from pathlib import Path
import re
import sys

icp = "苏ICP备2026066024号-2A"
beian_url = "https://beian.miit.gov.cn/"
external_re = re.compile(r"^(?:https?:)?//", re.IGNORECASE)
errors = []

class PageInspector(HTMLParser):
    def __init__(self):
        super().__init__()
        self.canonicals = []
        self.alternates = {}
        self.links = []
        self.lang_panels = set()
        self.external_assets = []

    def handle_starttag(self, tag, attrs):
        attr = {k.lower(): (v or "") for k, v in attrs}
        panel = attr.get("data-lang-panel")
        if panel:
            self.lang_panels.add(panel)
        if tag == "a":
            self.links.append(attr.get("href", ""))
        elif tag == "script":
            src = attr.get("src", "").strip()
            if external_re.match(src):
                self.external_assets.append(f"<script src={src!r}>")
        elif tag == "link":
            rels = {r.lower() for r in attr.get("rel", "").split()}
            href = attr.get("href", "").strip()
            if "canonical" in rels:
                self.canonicals.append(href)
            if "alternate" in rels and "hreflang" in attr:
                self.alternates[attr["hreflang"]] = href
            if "stylesheet" in rels and external_re.match(href):
                self.external_assets.append(f"<link rel=stylesheet href={href!r}>")

def inspect(path: Path) -> tuple[str, PageInspector]:
    text = path.read_text(encoding="utf-8")
    parser = PageInspector()
    parser.feed(text)
    parser.close()
    return text, parser

for slug in ("terms", "privacy"):
    page = Path(f"web/{slug}/index.html")
    if not page.is_file():
        errors.append(f"缺少官网法律页：{page}")
        continue
    html, info = inspect(page)
    expected_url = f"https://remote.code89757.com/{slug}/"
    if icp not in html:
        errors.append(f"{page} 缺少备案号：{icp}")
    if beian_url not in info.links:
        errors.append(f"{page} 缺少工信部备案链接：{beian_url}")
    if info.canonicals != [expected_url]:
        errors.append(f"{page} canonical 期望 [{expected_url}]，实际 {info.canonicals}")
    expected_alts = {"en": expected_url, "zh-Hans": f"{expected_url}?lang=zh", "x-default": expected_url}
    for lang, href in expected_alts.items():
        if info.alternates.get(lang) != href:
            errors.append(f"{page} hreflang={lang} 期望 {href}，实际 {info.alternates.get(lang)}")
    if not {"zh", "en"}.issubset(info.lang_panels):
        errors.append(f"{page} 缺少双语面板，实际 {sorted(info.lang_panels)}")
    for asset in info.external_assets:
        errors.append(f"{page} 不得引用外部资源：{asset}")

index_html, index_info = inspect(Path("web/index.html"))
if icp not in index_html:
    errors.append(f"web/index.html 缺少备案号：{icp}")
for href in ("/privacy", "/terms", beian_url):
    if href not in index_info.links:
        errors.append(f"web/index.html 缺少链接：{href}")

sitemap = Path("web/sitemap.xml").read_text(encoding="utf-8")
for slug in ("terms", "privacy"):
    for suffix in ("/", "/?lang=zh"):
        expected_loc = f"<loc>https://remote.code89757.com/{slug}{suffix}</loc>"
        if expected_loc not in sitemap:
            errors.append(f"web/sitemap.xml 缺少：{expected_loc}")

if errors:
    print("官网法律页静态门禁失败：", file=sys.stderr)
    for err in errors:
        print(f"- {err}", file=sys.stderr)
    raise SystemExit(1)
PY

echo "文档静态门禁通过：安装、App Store 与 Nightly/Release 说明保持一致。"
