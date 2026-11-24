// Starts the API docs a Serve API docs step answers with
// (AlterneraProxy.Plugins.ApiDocs.Page). What to show is in the page as
// data: #alternera-api-docs-config. The picker, when the page shows more
// than one definition, switches between them and keeps the pick in the
// URL as ?api=<name>, so a link opens the same one.
(function () {
  "use strict";

  // Swagger UI's own dark theme applies under html.dark-mode. The page is
  // dark or light as the reader picked with the theme button (kept in
  // localStorage, per origin), or else as their system is set, following
  // its changes while the page is open. alternera-api-docs-light marks a
  // light pick, so the page's own CSS stops following the system.
  var themeKey = "alternera-api-docs-theme";
  var system = window.matchMedia ? window.matchMedia("(prefers-color-scheme: dark)") : null;
  var themeButton = document.getElementById("alternera-api-docs-theme");

  // A pick the browser would not store (a private window) lasts until
  // the page is left.
  var unstored = null;

  function picked() {
    if (unstored) return unstored;
    try {
      var value = window.localStorage.getItem(themeKey);
      return value === "dark" || value === "light" ? value : null;
    } catch (_error) {
      return null;
    }
  }

  function applyTheme() {
    var choice = picked();
    var dark = choice ? choice === "dark" : !!(system && system.matches);
    var root = document.documentElement;
    root.classList.toggle("dark-mode", dark);
    root.classList.toggle("alternera-api-docs-light", !dark);
    if (themeButton) {
      themeButton.textContent = dark ? "☀ Light" : "☾ Dark";
      themeButton.setAttribute("aria-label", dark ? "Switch to the light theme" : "Switch to the dark theme");
      themeButton.dataset.theme = dark ? "dark" : "light";
    }
  }

  applyTheme();
  if (system && system.addEventListener) system.addEventListener("change", applyTheme);

  if (themeButton) {
    themeButton.hidden = false;
    themeButton.addEventListener("click", function () {
      var next = themeButton.dataset.theme === "dark" ? "light" : "dark";
      try {
        window.localStorage.setItem(themeKey, next);
        unstored = null;
      } catch (_error) {
        unstored = next;
      }
      applyTheme();
    });
  }

  var holder = document.getElementById("alternera-api-docs-config");
  var target = document.getElementById("alternera-api-docs-ui");
  if (!holder || !target || typeof window.SwaggerUIBundle !== "function") return;

  var config = JSON.parse(holder.textContent);
  var definitions = config.definitions || [];
  if (definitions.length === 0) return;

  var methods = ["get", "put", "post", "delete", "options", "head", "patch", "trace"];

  // A server given as a path (a definition's base path is written as
  // one) is on the host that serves this page: name that host, so the
  // Servers list reads http://api.example.com/v1, not /v1. A server that
  // names its own host stays as it is. Servers are listed for the whole
  // document, a path and an operation alike.
  function hostServers(servers) {
    return servers.map(function (server) {
      if (server && typeof server.url === "string" && server.url.charAt(0) === "/" &&
          server.url.charAt(1) !== "/") {
        return Object.assign({}, server, { url: window.location.origin + server.url });
      }
      return server;
    });
  }

  function withServers(object) {
    if (!object || !Array.isArray(object.servers)) return object;
    return Object.assign({}, object, { servers: hostServers(object.servers) });
  }

  function withHost(document) {
    if (!document || typeof document !== "object") return document;
    var copy = withServers(document);
    var paths = document.paths;
    if (paths && typeof paths === "object") {
      copy = copy === document ? Object.assign({}, document) : copy;
      copy.paths = {};
      Object.keys(paths).forEach(function (path) {
        var item = withServers(paths[path]);
        if (item && typeof item === "object") {
          var operations = {};
          methods.forEach(function (method) {
            var operation = withServers(item[method]);
            if (operation !== item[method]) operations[method] = operation;
          });
          if (Object.keys(operations).length > 0) item = Object.assign({}, item, operations);
        }
        copy.paths[path] = item;
      });
    }
    return copy;
  }

  function show(index) {
    var definition = definitions[index] || definitions[0];
    target.innerHTML = "";
    window.SwaggerUIBundle({
      domNode: target,
      spec: withHost(definition.document),
      deepLinking: false,
      defaultModelsExpandDepth: 1,
      supportedSubmitMethods: config.try_it_out ? methods : [],
      tryItOutEnabled: false
    });
  }

  var picker = document.getElementById("alternera-api-docs-picker");
  if (picker) {
    picker.addEventListener("change", function () {
      var index = Number(picker.value);
      var definition = definitions[index];
      if (definition && window.history && window.URL) {
        var url = new URL(window.location.href);
        url.searchParams.set("api", definition.name);
        window.history.replaceState(null, "", url.toString());
      }
      show(index);
    });
  }

  show(config.first || 0);
})();
