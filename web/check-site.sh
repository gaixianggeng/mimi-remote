#!/usr/bin/env bash
# Local browser smoke test. See docs/operations/website.md for setup.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
cache="$(bash ./scripts/development-cache-path.sh website-tools)"
export NODE_PATH="$cache/node_modules${NODE_PATH:+:$NODE_PATH}"
export PLAYWRIGHT_BROWSERS_PATH="$cache/browsers"
node - "${1:-8000}" "${2:-chrome}" <<'JS'
const { chromium, webkit } = require("playwright");
const assert = require("node:assert/strict");
const [, , port, engine] = process.argv;
assert.match(port, /^\d+$/);
assert(["chrome", "webkit"].includes(engine));
const origin = "http://127.0.0.1:" + port;

async function check(browser, width, lang, colorScheme) {
  const mobile = width < 500;
  const p = await browser.newPage({
    viewport: {width, height: mobile ? 844 : 900},
    isMobile: mobile, hasTouch: mobile, colorScheme, reducedMotion: "reduce",
    locale: lang === "zh" ? "zh-CN" : "en-US",
    ...(mobile ? {userAgent: "Mozilla/5.0 (iPhone) AppleWebKit/605.1.15 Mobile Safari/604.1"} : {})
  });
  p.setDefaultTimeout(8000);
  const errors = [];
  p.on("pageerror", e => errors.push(e.message));
  p.on("response", r => { if (r.status() >= 400) errors.push(r.url()); });
  const find = selector => p.locator(selector);
  const click = selector => mobile ? find(selector).tap() : find(selector).click();
  const fits = async () => {
    const size = await p.evaluate(() => document.documentElement.scrollWidth);
    assert(size <= width, p.url() + " overflows at " + width);
  };
  const images = async () => {
    await p.evaluate(async () => {
      const images = document.querySelectorAll("img[data-shot]");
      await Promise.all(Array.from(images, img => {
        img.loading = "eager";
        return img.decode();
      }));
    });
  };

  await p.goto(origin + "/");
  await fits();
  await images();
  assert.equal(await find("html").getAttribute("data-lang"), lang);
  assert.equal(await find("html").getAttribute("data-theme"), colorScheme);
  assert.equal(await p.evaluate(() => getComputedStyle(document.documentElement).scrollBehavior), "auto");
  assert.equal(await find(".intro .actions a:first-child").evaluate(el => el.classList.contains("ios")), mobile);
  if (mobile) {
    await click(".menu");
    assert(await find("#navigation").isVisible());
    await p.keyboard.press("Escape");
    assert(await find("#navigation").isHidden());
  }
  await click("[data-preview=changes]");
  await click("[data-theme-toggle]");
  await click("[data-lang-toggle]");
  await images();
  const nextLang = lang === "zh" ? "en" : "zh";
  const nextTheme = colorScheme === "dark" ? "light" : "dark";
  assert.equal(await find("#preview img").getAttribute("src"), "/assets/demo/changes-" + nextLang + "-" + nextTheme + ".webp?v=20261223d");
  assert.equal(new URL(p.url()).searchParams.get("lang"), nextLang);
  const setupHintLink = find(".setup-hint a");
  assert(await setupHintLink.isVisible());
  const setupHintURL = new URL(await setupHintLink.getAttribute("href"), origin);
  assert.equal(setupHintURL.pathname, "/start/");
  assert.equal(setupHintURL.searchParams.get("lang"), nextLang);
  await click("[data-lang-toggle]");
  assert.equal(new URL(await setupHintLink.getAttribute("href"), origin).searchParams.get("lang"), lang);
  await click("[data-theme-toggle]");
  await click("[data-preview=chat]");
  for (const scene of ["ask", "approve", "review", "progress"]) {
    await click(".next");
    await images();
    assert.equal(await find("[data-step][aria-pressed=true]").getAttribute("data-step"), scene);
    assert.equal(await find(".detail-shot img").getAttribute("src"), "/assets/demo/" + scene + "-" + lang + "-" + colorScheme + ".webp?v=20261223d");
  }
  await click("[data-step=ask]");
  await click(".play");
  await p.waitForFunction(() => document.querySelector("video").currentTime > 0);
  await find("video").evaluate(v => v.pause());
  await click("[data-zoom]");
  assert(await find("dialog").isVisible());
  if (mobile) {
    await find(".pan").evaluate(el => el.scrollLeft = el.scrollWidth);
    const close = await find(".close").boundingBox();
    assert(close.x >= 0 && close.x + close.width <= width);
    await click(".close");
  } else {
    await p.keyboard.press("Escape");
  }
  assert(await find("dialog").isHidden());
  await find("#compare summary").press("Enter");
  assert(await find("#compare p").isVisible());
  for (const platform of ["windows", "linux", "mac"]) {
    await click("[data-platform=" + platform + "]");
    await fits();
    const links = await find("[data-package]:visible a").evaluateAll(nodes => nodes.map(n => n.href));
    const files = links.map(url => url.split("/").pop());
    if (platform === "linux") {
      assert(files.includes("checksums.txt"));
      for (const arch of ["amd64", "arm64"]) assert(files.some(f => f.endsWith(arch + ".tar.gz")));
    } else {
      const installer = files.find(f => f.endsWith(platform === "mac" ? ".dmg" : ".exe"));
      assert(installer && files.includes(installer + ".sha256"));
    }
  }
  for (const slug of ["start", "updates", "terms", "privacy"]) {
    const target = await find('.footer a[href*="/' + slug + '"]').getAttribute("href");
    assert.equal(new URL(target, origin).searchParams.get("lang"), lang);
    assert((await p.goto(new URL(target, origin).href)).ok());
    await fits();
    assert.equal(await find("html").getAttribute("data-lang"), lang);
    await p.goto(origin + "/?lang=" + lang);
  }
  assert.deepEqual(errors, []);
  await p.close();
  console.log(engine, width, lang, colorScheme, "OK");
}

(async () => {
  const browser = engine === "webkit" ? await webkit.launch() : await chromium.launch({channel: "chrome"});
  try {
    await check(browser, 390, "zh", "light");
    await check(browser, 320, "en", "dark");
    await check(browser, 768, "zh", "dark");
    await check(browser, 1440, "en", "light");
  } finally {
    await browser.close();
  }
})().catch(err => { console.error(err); process.exitCode = 1; });
JS
