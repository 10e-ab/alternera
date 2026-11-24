// An API definition's docs (Components.ApiDocsPanel): Swagger UI
// (swagger-ui-dist), as its own script and style sheet so that app.js does
// not carry it. The ApiDocs hook (hooks/api_docs.js) injects both the first
// time docs are shown and calls window.AlterneraProxyApiDocs.render.
//
// Try it out does not use the browser's network: the API's hosts are
// reached through the proxy, and a call from the app's origin would be
// cross-origin. The hook passes a send(request) that the docs panel
// answers (Components.ApiDocsPanel, Components.ApiDocsTry); without one,
// Try it out is off.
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
const FOCUS_WAIT_MS = 3000;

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

  render(node, spec, { send, operation } = {}) {
    node.innerHTML = "";
    SwaggerUIBundle({
      // The operation the docs open at (data-operation, "METHOD /path").
      onComplete: () => window.AlterneraProxyApiDocs.focus(node, operation),
      domNode: node,
      spec,
      deepLinking: false,
      defaultModelsExpandDepth: 1,
      supportedSubmitMethods: send
        ? ["get", "put", "post", "delete", "options", "head", "patch", "trace"]
        : [],
      // swagger-client calls request.userFetch in place of fetch when set.
      requestInterceptor: (request) => {
        if (send) request.userFetch = (url, options) => tryThrough(send, url, options);
        return request;
      },
    });
  },

  // Opens operation "METHOD /path" in the drawn docs and scrolls to it;
  // nothing for none or one the document does not have. Swagger UI draws
  // after onComplete, so the operation is looked for again until it shows
  // (FOCUS_WAIT_MS at most).
  // A newer focus on the node cancels a search still waiting.
  focus(node, operation, waited = 0) {
    if (waited === 0) clearTimeout(node.alterneraFocusTimer);
    const match = operation && /^([A-Za-z]+) (\/\S*)$/.exec(operation);
    if (!match) return;
    const method = match[1].toLowerCase();
    const block = [...node.querySelectorAll(`.opblock.opblock-${method}`)].find(
      (el) => el.querySelector(".opblock-summary-path")?.dataset.path === match[2],
    );
    if (!block) {
      if (waited < FOCUS_WAIT_MS) {
        node.alterneraFocusTimer = setTimeout(
          () => this.focus(node, operation, waited + 100),
          100,
        );
      }
      return;
    }
    if (!block.classList.contains("is-open")) {
      block.querySelector(".opblock-summary-control")?.click();
    }
    block.scrollIntoView({ block: "start", behavior: "smooth" });
  },
};

// Swagger UI's request, sent by the docs panel, as the Response it expects.
async function tryThrough(send, url, options) {
  const body = options.body;
  if (body != null && typeof body !== "string" && !(body instanceof URLSearchParams)) {
    throw new Error("Only a text body is sent from here: no files or multipart forms.");
  }

  const reply = await send({
    method: options.method || "GET",
    url,
    headers: plainHeaders(options.headers),
    body: body == null ? null : String(body),
  });

  if (reply.error) throw new Error(reply.error);

  const headers = new Headers();
  for (const [name, value] of reply.headers) {
    try {
      headers.append(name, value);
    } catch (_err) {
      // A header the browser does not take; the rest still show.
    }
  }

  const bytes =
    reply.encoding === "base64"
      ? Uint8Array.from(atob(reply.body), (c) => c.charCodeAt(0))
      : reply.body;
  // A status of no body (204, 304) takes none; a status out of the range a
  // Response holds shows as 599 with the real one in a header.
  const status = reply.status >= 200 && reply.status <= 599 ? reply.status : 599;
  if (status !== reply.status) headers.set("alternera-status", String(reply.status));
  const nullBody = [204, 205, 304].includes(status) || bytes === "";
  return new Response(nullBody ? null : bytes, { status, headers });
}

function plainHeaders(headers) {
  if (!headers) return {};
  if (headers instanceof Headers) return Object.fromEntries(headers.entries());
  const out = {};
  for (const [name, value] of Object.entries(headers)) out[name] = String(value);
  return out;
}
