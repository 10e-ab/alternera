// The API definition's Docs tab (Workbench.ApiDefinitionItem): Swagger UI
// (swagger-ui-dist), as its own script and style sheet so that app.js does
// not carry it. The ApiDocs hook (hooks/api_docs.js) injects both the first
// time a Docs tab opens and calls window.AlterneraProxyApiDocs.render.
//
// Try it out is off: the browser would send the requests straight to the
// API's hosts. An example is tried from its own tab instead.
import SwaggerUIBundle from "swagger-ui-dist/swagger-ui-bundle.js";
import "swagger-ui-dist/swagger-ui.css";

window.AlterneraProxyApiDocs = {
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
