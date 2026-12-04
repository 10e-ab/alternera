// Renders a ```mermaid block from the user guide (see UserDocs) in the
// browser, in the active theme.
//
// The element is <pre phx-hook="MermaidDiagram" phx-update="ignore"> whose
// text is the diagram source. mermaid itself lives in the separate docs
// bundle (assets/js/docs.js, built as an ES module with code splitting; its
// URL is on the nearest [data-docs-js] ancestor) and is loaded once per
// page load as <script type="module">, so mermaid fetches only the chunk of
// the diagram type on the page. The diagram is re-rendered whenever
// data-theme on <html> changes, so the light/dark toggle applies to
// diagrams too.

let mermaidLoader = null;

function loadMermaid(src) {
  if (window.mermaid) return Promise.resolve(window.mermaid);
  if (mermaidLoader) return mermaidLoader;

  mermaidLoader = new Promise((resolve, reject) => {
    const script = document.createElement("script");
    script.type = "module";
    script.src = src;
    script.onload = () => resolve(window.mermaid);
    script.onerror = () => {
      mermaidLoader = null;
      reject(new Error(`failed to load ${src}`));
    };
    document.head.appendChild(script);
  });

  return mermaidLoader;
}

function currentTheme() {
  return document.documentElement.getAttribute("data-theme") === "dark" ? "dark" : "default";
}

export default {
  mounted() {
    this.source = this.el.textContent;
    this.renderedTheme = null;

    const host = this.el.closest("[data-docs-js]");
    const src = host ? host.dataset.docsJs : "/assets/js/docs/docs.js";

    this.observer = new MutationObserver(() => this.render());
    this.observer.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });

    loadMermaid(src)
      .then(() => this.render())
      .catch((err) => {
        console.error("MermaidDiagram:", err);
        this.el.classList.add("mermaid-failed");
      });
  },

  destroyed() {
    if (this.observer) this.observer.disconnect();
  },

  async render() {
    const mermaid = window.mermaid;
    if (!mermaid) return;

    const theme = currentTheme();
    if (theme === this.renderedTheme) return;
    this.renderedTheme = theme;

    // The dark theme draws edge labels #ccc on #585858, 4.4:1, under
    // WCAG AA's 4.5:1; gray-700 behind them gives 7.6:1.
    const themeVariables = theme === "dark" ? { edgeLabelBackground: "#374151" } : {};
    // Mermaid 12 lays out with ELK and draws the "neo" look by default;
    // dagre and "classic" keep the guide's diagrams as they were drawn.
    mermaid.initialize({
      startOnLoad: false,
      theme,
      themeVariables,
      securityLevel: "strict",
      layout: "dagre",
      look: "classic",
    });

    try {
      const id = `${this.el.id}-svg-${Date.now()}`;
      const { svg } = await mermaid.render(id, this.source);
      this.el.innerHTML = svg;
      this.el.classList.add("mermaid-rendered");
    } catch (err) {
      console.error("MermaidDiagram: render failed", err);
      this.el.textContent = this.source;
      this.el.classList.add("mermaid-failed");
    }
  },
};
