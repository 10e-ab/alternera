// ApiDocs: an API definition's docs panel (Components.ApiDocsPanel).
//
// The hook sits on the tab's panel; data-src and data-css name the
// separate bundle (assets/js/api_docs.js), injected once per page load
// from our own origin, which the CSP's script-src 'self' allows. The
// document comes from the server on demand: the hook pushes
// "api_docs_document" {version} to the component (data-target) and
// renders the reply's {document}, or shows its {error}. A patch that
// changes data-version (the version picker) or data-revision (the
// definition saved, here or elsewhere) reads the document again; one that
// changes only data-operation ("METHOD /path") opens that operation.
// The rendered docs live in a child with phx-update="ignore", so patches
// leave them alone.
//
// With data-try="true", Try it out sends through the component: the hook
// pushes "api_docs_try" {ref, method, url, headers, body} and the answer
// comes as an "api_docs_try_result" event with the same ref (every docs
// panel on the page hears it, so the ref names this hook).

let loader = null;

function load(src, css) {
  if (window.AlterneraProxyApiDocs) return Promise.resolve(window.AlterneraProxyApiDocs);
  if (loader) return loader;

  if (css && !document.querySelector(`link[data-api-docs-css]`)) {
    const link = document.createElement("link");
    link.rel = "stylesheet";
    link.href = css;
    link.dataset.apiDocsCss = "true";
    document.head.appendChild(link);
  }

  loader = new Promise((resolve, reject) => {
    const script = document.createElement("script");
    script.src = src;
    script.onload = () => resolve(window.AlterneraProxyApiDocs);
    script.onerror = () => {
      loader = null;
      reject(new Error(`failed to load ${src}`));
    };
    document.head.appendChild(script);
  });

  return loader;
}

// A Try with no answer by then is given up (the proxy's own replay waits
// 120 s for the upstream).
const TRY_TIMEOUT_MS = 130_000;
let hookCount = 0;

const ApiDocs = {
  mounted() {
    this.shown = null;
    this.attached = false;
    this.prefix = `${this.el.id}:${(hookCount += 1)}:`;
    this.tries = 0;
    this.pending = new Map();
    this.handleEvent("api_docs_try_result", (reply) => {
      const waiting = reply && this.pending.get(reply.ref);
      if (!waiting) return;
      this.pending.delete(reply.ref);
      clearTimeout(waiting.timer);
      waiting.resolve(reply);
    });
    this.show();
  },

  destroyed() {
    if (this.attached && window.AlterneraProxyApiDocs) window.AlterneraProxyApiDocs.detach();
    for (const { timer, resolve } of this.pending.values()) {
      clearTimeout(timer);
      resolve({ error: "The docs closed before the answer came." });
    }
    this.pending.clear();
  },

  send(request) {
    const ref = `${this.prefix}${(this.tries += 1)}`;
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(ref);
        resolve({ error: "No answer came in time." });
      }, TRY_TIMEOUT_MS);
      this.pending.set(ref, { resolve, timer });
      this.pushEventTo(this.el, "api_docs_try", { ref, ...request });
    });
  },

  updated() {
    if (this.key() !== this.shown) {
      this.show();
    } else if (this.el.dataset.operation !== this.operation) {
      // Another operation asked for (data-operation): move there.
      this.operation = this.el.dataset.operation;
      const target = this.el.querySelector("[data-api-docs-target]");
      if (target && window.AlterneraProxyApiDocs) {
        window.AlterneraProxyApiDocs.focus(target, this.operation);
      }
    }
  },

  key() {
    return `${this.el.dataset.version}@${this.el.dataset.revision}`;
  },

  show() {
    const version = this.el.dataset.version;
    const key = this.key();
    this.shown = key;
    const target = this.el.querySelector("[data-api-docs-target]");
    const status = this.el.querySelector("[data-api-docs-status]");
    if (!target) return;

    const say = (text) => {
      if (status) {
        status.textContent = text;
        status.hidden = !text;
      }
    };

    say("Loading…");

    load(this.el.dataset.src, this.el.dataset.css)
      .then((docs) => {
        if (!this.attached) {
          docs.attach();
          this.attached = true;
        }
        this.pushEventTo(this.el, "api_docs_document", { version }, (reply) => {
          // A newer pick or save replaced this one while it was read.
          if (this.shown !== key) return;

          if (reply && reply.document) {
            say("");
            const send =
              this.el.dataset.try === "true" ? (request) => this.send(request) : null;
            this.operation = this.el.dataset.operation;
            docs.render(target, reply.document, { send, operation: this.operation });
          } else {
            target.innerHTML = "";
            say((reply && reply.error) || "The document could not be read.");
          }
        });
      })
      .catch((err) => {
        console.error("ApiDocs:", err);
        say("The docs viewer could not be loaded.");
      });
  },
};

export default ApiDocs;
