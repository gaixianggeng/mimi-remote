// English is the static fallback. Only translate leaf text, never replace controls.
(() => {
  "use strict";
  const root = document.documentElement;
  const one = selector => document.querySelector(selector);
  const all = selector => document.querySelectorAll(selector);
  const remember = (key, value) => {
    try { localStorage.setItem("mimi-" + key, value); } catch { /* Storage is optional. */ }
  };
  const assetVersion = "20261223d";
  const canonical = one('link[rel="canonical"]');
  const base = canonical.href;
  const description = one('meta[name="description"]');
  const englishDescription = description.content;
  const languageButton = one("[data-lang-toggle]");
  const themeButton = one("[data-theme-toggle]");
  const system = matchMedia("(prefers-color-scheme: dark)");
  const english = new Map();
  all("[data-zh]").forEach(el => english.set(el, el.textContent));
  const links = Array.from(all("[data-preserve-lang]"), el => [el, el.href]);
  const attributes = [
    ...Array.from(all("[data-alt-zh]"), el => [el, "alt", el.alt, el.dataset.altZh]),
    ...Array.from(all("[data-label-zh]"), el => [el, "aria-label", el.getAttribute("aria-label"), el.dataset.labelZh])
  ];
  const isChinese = () => root.dataset.lang === "zh";
  const local = (zh, en) => isChinese() ? zh : en;

  const tour = one(".detail-shot img");
  const preview = one("#preview img");
  const descriptions = {
    changes: ["在 iPhone 上查看 Editor.swift 的改动和测试记录", "Changes to Editor.swift and test output on iPhone"],
    ask: ["选择停笔一秒后保存或每次输入后保存", "Choose to save on pause or on every keystroke"],
    approve: ["批准或拒绝运行草稿测试的命令", "Allow or deny the draft test command"],
    review: ["离开编辑器时保存草稿的代码差异和测试记录", "Code diff and test results for saving a draft on exit"]
  };
  function setShot(img, scene) {
    img.dataset.shot = scene;
    const url = "/assets/demo/" + [scene, root.dataset.lang, root.dataset.theme].join("-") + ".webp?v=" + assetVersion;
    if (img.getAttribute("src") !== url) {
      const changing = img.hasAttribute("src");
      img.src = url;
      if (changing && img.animate) {
        img.onload = () => {
          if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
            img.animate([{ opacity: .58 }, { opacity: 1 }], { duration: 220, easing: "ease-out" });
          }
        };
      }
    }
    if (descriptions[scene]) img.alt = local(...descriptions[scene]);
    else if (img.dataset.altZh) img.alt = local(img.dataset.altZh, img.dataset.altEn);
  }

  const steps = Array.from(all("[data-step]"));
  const next = one(".next");
  let stepIndex = 0;
  function showStep(index) {
    stepIndex = index;
    steps.forEach((button, i) => button.setAttribute("aria-pressed", String(i === index)));
    setShot(tour, steps[index].dataset.step);
    next.textContent = index === steps.length - 1 ? local("回到开头", "Start over") : local("下一步", "Next");
    const caption = steps[index].querySelector("small").textContent;
    one(".step-caption").textContent = caption;
  }

  function updateMedia() {
    const dark = root.dataset.theme === "dark";
    themeButton.setAttribute("aria-label", dark ? local("切换到浅色", "Use light appearance") : local("切换到深色", "Use dark appearance"));
    all("[data-shot]").forEach(img => setShot(img, img.dataset.shot));
    if (steps.length) showStep(stepIndex);
  }

  function applyLanguage(lang) {
    root.dataset.lang = lang;
    root.lang = isChinese() ? "zh-Hans" : "en";
    for (const [el, text] of english) el.textContent = local(el.dataset.zh, text);
    for (const [el, name, en, zh] of attributes) el.setAttribute(name, local(zh, en));
    description.content = local(description.dataset.descriptionZh, englishDescription);
    languageButton.textContent = local("EN", "中文");
    languageButton.setAttribute("aria-label", local("EN · 切换到英文", "中文 · Switch to Chinese"));
    const explicit = new URL(location.href).searchParams.get("lang");
    canonical.href = base + (explicit === "zh" ? "?lang=zh" : "");
    for (const [el, original] of links) {
      const url = new URL(original);
      if (explicit === "zh" || explicit === "en") url.searchParams.set("lang", lang);
      el.href = url.href;
    }
    one('meta[property="og:url"]').content = canonical.href;
    one('meta[property="og:locale"]').content = local("zh_CN", "en_US");
    one('meta[property="og:locale:alternate"]').content = local("en_US", "zh_CN");
    all('meta[property="og:title"],meta[name="twitter:title"]').forEach(el => el.content = document.title);
    all('meta[property="og:description"],meta[name="twitter:description"]').forEach(el => el.content = description.content);
    updateMedia();
  }

  languageButton.addEventListener("click", () => {
    const lang = local("en", "zh");
    remember("lang", lang);
    const url = new URL(location.href);
    url.searchParams.set("lang", lang);
    history.replaceState(history.state, "", url);
    applyLanguage(lang);
  });
  themeButton.addEventListener("click", () => {
    root.dataset.theme = root.dataset.theme === "light" ? "dark" : "light";
    remember("theme", root.dataset.theme);
    updateMedia();
  });
  system.addEventListener("change", event => {
    try { if (localStorage.getItem("mimi-theme")) return; } catch { /* Follow system. */ }
    root.dataset.theme = event.matches ? "dark" : "light";
    updateMedia();
  });

  // Navigation remains a list of real links on small screens and deep links.
  const menu = one(".menu");
  const nav = one("#navigation");
  function toggleMenu(open) {
    nav.classList.toggle("open", open);
    menu.setAttribute("aria-expanded", String(open));
  }
  menu.addEventListener("click", () => {
    const opening = !nav.classList.contains("open");
    toggleMenu(opening);
    if (opening) nav.querySelector("a").focus();
  });
  document.addEventListener("click", event => {
    if (!menu.contains(event.target)) toggleMenu(false);
  });
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && nav.classList.contains("open")) {
      toggleMenu(false);
      menu.focus();
    }
  });
  document.addEventListener("focusin", event => {
    if (!nav.contains(event.target) && !menu.contains(event.target)) toggleMenu(false);
  });

  if (steps.length) {
    const caption = document.createElement("p");
    caption.className = "step-caption";
    caption.setAttribute("aria-live", "polite");
    one(".steps").after(caption);
    steps.forEach((button, index) => button.addEventListener("click", () => showStep(index)));
    next.addEventListener("click", () => showStep((stepIndex + 1) % steps.length));
    all("[data-preview]").forEach(button => button.addEventListener("click", () => {
      all("[data-preview]").forEach(el => el.setAttribute("aria-pressed", String(el === button)));
      setShot(preview, button.dataset.preview);
    }));

    const movie = one(".recording video");
    const play = one(".play");
    movie.controls = false;
    play.addEventListener("click", () => {
      const viaKeyboard = play.matches(":focus-visible");
      movie.controls = true;
      play.hidden = true;
      if (viaKeyboard) movie.focus();
      movie.play().catch(() => { play.hidden = false; });
    });
    movie.addEventListener("ended", () => {
      movie.controls = false;
      play.hidden = false;
      if (document.activeElement === movie) play.focus();
    });

    const dialog = one("dialog");
    const pan = one(".pan");
    one("[data-zoom]").addEventListener("click", () => {
      const image = one(".tablet img").cloneNode();
      image.removeAttribute("data-shot");
      image.loading = "eager";
      pan.replaceChildren(image);
      dialog.showModal();
      // Start at the code, keeping the sidebar within reach on narrow screens.
      pan.scrollLeft = pan.scrollWidth * .28;
      pan.scrollTop = 0;
    });
    dialog.addEventListener("click", event => {
      if (event.target === dialog || event.target.closest(".close")) dialog.close();
    });

    const ua = navigator.userAgent;
    const mobile = /iPhone|iPad|iPod/.test(ua) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
    root.classList.toggle("apple-mobile", mobile);
    if (mobile) one(".intro .actions").prepend(one(".ios"));
    function choosePlatform(os) {
      all("[data-platform]").forEach(button => button.setAttribute("aria-pressed", String(button.dataset.platform === os)));
      all("[data-package]").forEach(el => el.hidden = el.dataset.package !== os);
    }
    all("[data-platform]").forEach(el => el.addEventListener("click", () => choosePlatform(el.dataset.platform)));
    const auto = /Windows/.test(ua) ? "windows" : /Linux/.test(ua) && !/Android/.test(ua) ? "linux" : "mac";
    function showLinkedSection() {
      const target = location.hash.slice(1);
      if (["mac", "linux", "windows"].includes(target)) {
        choosePlatform(target);
        one("#download").scrollIntoView({behavior: "instant"});
      }
      if (target === "compare" || target === "compare-title") one("#compare").open = true;
    }
    choosePlatform(auto);
    window.addEventListener("hashchange", showLinkedSection);
    showLinkedSection();
  }

  all("[data-shot]").forEach(img => img.dataset.altEn = img.alt);
  const requested = new URL(location.href).searchParams.get("lang");
  applyLanguage(root.dataset.lang || (requested === "zh" ? "zh" : "en"));
  root.classList.add("enhanced");
})();
