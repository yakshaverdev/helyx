// The theme before the first paint: the Theme setting, else the system.
(function () {
  var pref = "system";
  try {
    pref = JSON.parse(localStorage.getItem("helyx:prefs") || "{}")["appearance.theme"] || "system";
  } catch (e) {}
  var dark = pref === "dark" || (pref !== "light" && window.matchMedia("(prefers-color-scheme: dark)").matches);
  document.documentElement.dataset.theme = dark ? "dark" : "light";
})();
