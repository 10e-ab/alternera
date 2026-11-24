// The API definition's Docs tab (Workbench.ApiDefinitionItem): Swagger UI
// (swagger-ui-dist), as its own script and style sheet so that app.js does
// not carry it. The ApiDocs hook (hooks/api_docs.js) injects both the first
// time a Docs tab opens and calls window.AlterneraProxyApiDocs.render.
//
// Try it out is off: the browser would send the requests straight to the
// API's hosts. An example is tried from its own tab instead.
import SwaggerUIBundle from "swagger-ui-dist/swagger-ui-bundle.js";
import "swagger-ui-dist/swagger-ui.css";
import "./api_docs.css";

// Swagger UI's own dark theme applies under html.dark-mode: while a Docs
// tab is open, keep that class in step with the app's theme (data-theme
// on <html>, which the theme toggle and the system preference set). The
// class is taken off when the last one closes, as Swagger's CSS also
// paints the whole page under it.
const root = document.documentElement;
const syncTheme = () =>
  root.classList.toggle("dark-mode", root.getAttribute("data-theme") === "dark");
let open = 0;
let observer = null;

window.AlterneraProxyApiDocs = {
  attach() {
    open += 1;
    if (!observer) {
      observer = new MutationObserver(syncTheme);
      observer.observe(root, { attributes: true, attributeFilter: ["data-theme"] });
    }
    syncTheme();
  },

  detach() {
    open = Math.max(0, open - 1);
    if (open === 0 && observer) {
      observer.disconnect();
      observer = null;
      root.classList.remove("dark-mode");
    }
  },

  render(node, spec) {
    node.innerHTML = "";
    SwaggerUIBundle({
      domNode: node,
      spec,
      deepLinking: false,
      defaultModelsExpandDepth: 1,
      supportedSubmitMethods: [],
    });
  },
};
