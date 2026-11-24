// Starts the API docs a Serve API docs step answers with
// (AlterneraProxy.Plugins.ApiDocs.Page). What to show is in the page as
// data: #alternera-api-docs-config. The picker, when the page shows more
// than one definition, switches between them and keeps the pick in the
// URL as ?api=<name>, so a link opens the same one.
(function () {
  "use strict";

  var holder = document.getElementById("alternera-api-docs-config");
  var target = document.getElementById("alternera-api-docs-ui");
  if (!holder || !target || typeof window.SwaggerUIBundle !== "function") return;

  var config = JSON.parse(holder.textContent);
  var definitions = config.definitions || [];
  if (definitions.length === 0) return;

  var methods = ["get", "put", "post", "delete", "options", "head", "patch", "trace"];

  function show(index) {
    var definition = definitions[index] || definitions[0];
    target.innerHTML = "";
    window.SwaggerUIBundle({
      domNode: target,
      spec: definition.document,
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
