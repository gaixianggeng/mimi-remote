/* Mimi Remote — 法律文档页（/terms、/privacy）渐进增强交互。
   与首页共享 mimi-lang / mimi-theme 存储键；无 JS 时页面仍完整可读。 */
(function () {
  "use strict";

  var LANG_KEY = "mimi-lang";
  var THEME_KEY = "mimi-theme";
  var root = document.documentElement;
  var body = document.body;
  var metaDescription = document.querySelector('meta[name="description"]');
  var queryMatch = /[?&]lang=(en|zh)\b/.exec(location.search);
  var explicitQueryLang = queryMatch ? queryMatch[1] : null;

  var LANG_LABEL = { en: "中文", zh: "EN" };
  var LANG_ARIA = { en: "切换到中文", zh: "Switch to English" };
  var THEME_ARIA = {
    en: { light: "Switch to dark appearance", dark: "Switch to light appearance" },
    zh: { light: "切换到深色外观", dark: "切换到浅色外观" }
  };

  var lang = root.getAttribute("data-lang") === "zh" ? "zh" : "en";
  var theme = root.getAttribute("data-theme") === "dark" ? "dark" : "light";

  function each(selector, fn) {
    Array.prototype.forEach.call(document.querySelectorAll(selector), fn);
  }

  function readStored(key, allowed) {
    try {
      var value = localStorage.getItem(key);
      return allowed.indexOf(value) > -1 ? value : null;
    } catch (e) {
      return null;
    }
  }

  function store(key, value) {
    try {
      localStorage.setItem(key, value);
    } catch (e) {}
  }

  /* 仅当通过 ?lang= 进入且未手动覆写偏好时，跨站内页面链接透传同一语言参数。 */
  function syncNavQuery(activeQueryLang) {
    each("a[data-base-href]", function (link) {
      var base = link.getAttribute("data-base-href");
      link.setAttribute("href", activeQueryLang ? base + "?lang=" + activeQueryLang : base);
    });
  }

  function syncLocationLang(next) {
    if (!window.history || !history.replaceState || !explicitQueryLang) return;
    var url = location.pathname;
    if (typeof URLSearchParams === "function") {
      var params = new URLSearchParams(location.search);
      params.set("lang", next);
      url += "?" + params.toString();
    } else {
      url += "?lang=" + next;
    }
    var hash = mappedHash(next) || location.hash;
    history.replaceState(null, "", url + hash);
    explicitQueryLang = next;
    var canon = document.querySelector('link[rel="canonical"]');
    if (canon) {
      var baseCanon = canon.getAttribute("href").split("?")[0];
      canon.setAttribute("href", next === "zh" ? baseCanon + "?lang=zh" : baseCanon);
    }
  }

  function mappedHash(next) {
    var hash = location.hash;
    if (!hash) return null;
    var mapped = null;
    if (hash === "#doc-zh" || hash === "#doc-en") {
      mapped = "#doc-" + next;
    } else if (/^#(zh|en)-/.test(hash)) {
      mapped = "#" + next + hash.slice(3);
    }
    return mapped && mapped !== hash && document.getElementById(mapped.slice(1)) ? mapped : null;
  }

  function swapHashLanguage(next) {
    if (!window.history || !history.replaceState) return;
    var mapped = mappedHash(next);
    if (mapped) {
      history.replaceState(null, "", location.pathname + location.search + mapped);
    }
  }

  function labelThemeToggles() {
    each("[data-theme-toggle]", function (btn) {
      btn.setAttribute("aria-label", THEME_ARIA[lang][theme]);
    });
  }

  function applyLang(next, remember) {
    lang = next;
    root.setAttribute("data-lang", lang);
    root.setAttribute("lang", lang === "zh" ? "zh-Hans" : "en");

    var title = body.getAttribute("data-title-" + lang);
    if (title) document.title = title;
    var desc = body.getAttribute("data-desc-" + lang);
    if (metaDescription && desc) metaDescription.setAttribute("content", desc);

    each("[data-lang-panel]", function (el) {
      el.hidden = el.getAttribute("data-lang-panel") !== lang;
    });
    each("[data-label-zh][data-label-en]", function (el) {
      el.setAttribute("aria-label", el.getAttribute("data-label-" + lang));
    });
    each("[data-lang-toggle]", function (btn) {
      btn.textContent = LANG_LABEL[lang];
      btn.setAttribute("aria-label", LANG_ARIA[lang]);
    });

    labelThemeToggles();
    if (remember) {
      store(LANG_KEY, lang);
      /* 若 URL 原本带有 ?lang=，同步改写该参数，避免刷新时回退到旧语言。 */
      if (explicitQueryLang) syncLocationLang(lang);
      else swapHashLanguage(lang);
    }
    syncNavQuery(explicitQueryLang);
  }

  function applyTheme(next, remember) {
    theme = next;
    root.setAttribute("data-theme", theme);
    labelThemeToggles();
    if (remember) store(THEME_KEY, theme);
  }

  function initHeaderHairline() {
    var header = document.querySelector("[data-header]");
    if (!header) return;
    var ticking = false;
    var update = function () {
      ticking = false;
      header.classList.toggle("is-scrolled", window.scrollY > 4);
    };
    var schedule = function () {
      if (!ticking) {
        ticking = true;
        requestAnimationFrame(update);
      }
    };
    addEventListener("scroll", schedule, { passive: true });
    update();
  }

  function init() {
    each("a[data-preserve-lang]", function (link) {
      link.setAttribute("data-base-href", link.getAttribute("href"));
    });

    /* 未传 ?lang= 但外部直接锚点指向某语言章节时，切换至对应语言避免目标被隐藏。 */
    if (!explicitQueryLang && location.hash) {
      if (/^#(doc-zh|zh-)/.test(location.hash)) lang = "zh";
      else if (/^#(doc-en|en-)/.test(location.hash)) lang = "en";
    }

    applyLang(lang, false);
    applyTheme(theme, false);

    each("[data-lang-toggle]", function (btn) {
      btn.addEventListener("click", function () {
        applyLang(lang === "en" ? "zh" : "en", true);
      });
    });
    each("[data-theme-toggle]", function (btn) {
      btn.addEventListener("click", function () {
        applyTheme(theme === "light" ? "dark" : "light", true);
      });
    });

    if (window.matchMedia && !readStored(THEME_KEY, ["light", "dark"])) {
      var mq = matchMedia("(prefers-color-scheme: dark)");
      var onSystem = function (event) {
        if (!readStored(THEME_KEY, ["light", "dark"])) {
          applyTheme(event.matches ? "dark" : "light", false);
        }
      };
      if (mq.addEventListener) mq.addEventListener("change", onSystem);
      else if (mq.addListener) mq.addListener(onSystem);
    }

    initHeaderHairline();
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
  else init();
})();
