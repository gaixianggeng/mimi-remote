// Run before CSS so the first paint and the first screenshot match.
(() => {
  const root = document.documentElement;
  const query = new URLSearchParams(location.search).get("lang");
  const stored = key => {
    try { return localStorage.getItem("mimi-" + key); } catch { return null; }
  };
  const preferred = (navigator.languages || [navigator.language])
    .map(code => code.split("-")[0]).find(code => ["en", "zh"].includes(code));
  const lang = [query, stored("lang"), preferred, "en"].find(code => ["en", "zh"].includes(code));
  const theme = stored("theme");
  root.dataset.theme = ["light", "dark"].includes(theme)
    ? theme : matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  root.dataset.lang = lang;
  root.lang = lang === "zh" ? "zh-Hans" : "en";
  const scene = document.currentScript.dataset.hero;
  if (scene) {
    const preload = document.createElement("link");
    preload.as = "image";
    preload.rel = "preload";
    preload.href = "/assets/demo/" + [scene, lang, root.dataset.theme].join("-") + ".webp?v=20261223d";
    document.head.append(preload);
  }
})();
