// EditorColumns: collapsible columns in the pipeline editor
// (PipelinesLive.Editor, on its root, `[data-pipeline-editor]`).
//
// The hook owns one attribute, data-collapsed on its element: the columns
// collapsed, space-separated ("details", "pipeline", "preview"). It is kept
// out of LiveView patches with ignoreAttributes, so a re-render (every
// keystroke in the form re-renders the editor) leaves it alone. Everything
// else is CSS in the editor's colocated style: which control shows, which
// content is hidden (display: none, so fields are still submitted and
// hooks such as the Lua editor keep their state) and the grid templates,
// per breakpoint.
//
// The wanted set is remembered per browser in localStorage. The host may
// fold more (`data-forced-collapsed`, server-rendered: the flow's Parallel
// layout folds Preview in History and Details in Tests); those are added
// and never stored. What is applied never collapses every column: Pipeline
// (the steps) is expanded then.
//
// The controls are spans with role="button" (a read-only editor's disabled
// fieldset would disable real buttons), so Enter and Space are handled here.

const KEY = "pipelineEditor.collapsedColumns";
const COLUMNS = ["details", "pipeline", "preview"];
const FOCUSABLE =
  'input:not([type="hidden"]):not([disabled]), select:not([disabled]), textarea:not([disabled]), ' +
  'button:not([disabled]), a[href], [contenteditable="true"], [tabindex]:not([tabindex="-1"])';

function load() {
  try {
    const stored = JSON.parse(localStorage.getItem(KEY) || "[]");
    return Array.isArray(stored) ? stored.filter((c) => COLUMNS.includes(c)) : [];
  } catch (err) {
    console.warn("EditorColumns: could not read the collapsed columns", err);
    return [];
  }
}

function save(columns) {
  try {
    localStorage.setItem(KEY, JSON.stringify(columns));
  } catch (err) {
    console.warn("EditorColumns: could not store the collapsed columns", err);
  }
}

function visible(el) {
  return el.getClientRects().length > 0;
}

export default {
  mounted() {
    this.wanted = new Set(load());
    this.js().ignoreAttributes(this.el, ["data-collapsed"]);

    this.onClick = (event) => {
      const control = event.target.closest("[data-editor-toggle]");
      if (!control || !this.el.contains(control)) return;
      event.preventDefault();
      this.toggle(control.dataset.editorToggle);
    };

    this.onKeydown = (event) => {
      if (event.key !== "Enter" && event.key !== " ") return;
      const control = event.target;
      if (!control.matches || !control.matches("[data-editor-toggle]")) return;
      event.preventDefault();
      this.toggle(control.dataset.editorToggle);
    };

    this.el.addEventListener("click", this.onClick);
    this.el.addEventListener("keydown", this.onKeydown);
    this.apply();
  },

  updated() {
    this.apply();
  },

  forced() {
    return (this.el.dataset.forcedCollapsed || "").split(" ").filter((c) => COLUMNS.includes(c));
  },

  applied() {
    const forced = this.forced();
    const collapsed = COLUMNS.filter((c) => this.wanted.has(c) || forced.includes(c));
    return collapsed.length === COLUMNS.length ? collapsed.filter((c) => c !== "pipeline") : collapsed;
  },

  apply() {
    const value = this.applied().join(" ");
    if (this.el.getAttribute("data-collapsed") !== value) {
      this.el.setAttribute("data-collapsed", value);
    }
  },

  toggle(column) {
    const collapsed = this.applied();
    const collapsing = !collapsed.includes(column);

    if (collapsing) {
      if (collapsed.length + 1 >= COLUMNS.length) return;
      this.wanted.add(column);
    } else {
      this.wanted.delete(column);
    }

    save([...this.wanted]);
    this.apply();
    // A CodeMirror editor shown again measures itself on a window resize.
    window.dispatchEvent(new Event("resize"));
    this.focusAfter(column, collapsing);
  },

  focusAfter(column, collapsed) {
    if (collapsed) {
      const strip = this.el.querySelector(`[data-editor-strip="${column}"]`);
      if (strip && visible(strip)) strip.focus();
      return;
    }

    const content = this.el.querySelector(`[data-editor-content="${column}"]`);
    if (!content) return;
    const target = Array.from(content.querySelectorAll(FOCUSABLE)).find(visible);
    if (target) target.focus();
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick);
    this.el.removeEventListener("keydown", this.onKeydown);
  },
};
