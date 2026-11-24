// ApiDocs: the API definition's Docs tab (Workbench.ApiDefinitionItem).
//
// The hook sits on the tab's panel; data-src and data-css name the
// separate bundle (assets/js/api_docs.js), injected once per page load
// from our own origin, which the CSP's script-src 'self' allows. The
// document comes from the server on demand: the hook pushes
// "api_docs_document" {version} to the component (data-target) and
// renders the reply's {document}, or shows its {error}. A patch that
// changes data-version (the version picker) or data-revision (the
// definition saved, here or elsewhere) reads the document again.
// The rendered docs live in a child with phx-update="ignore", so patches
// leave them alone.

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

const ApiDocs = {
  mounted() {
    this.shown = null;
    this.attached = false;
    this.show();
  },

  destroyed() {
    if (this.attached && window.AlterneraProxyApiDocs) window.AlterneraProxyApiDocs.detach();
  },

  updated() {
    if (this.key() !== this.shown) this.show();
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
            docs.render(target, reply.document);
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
