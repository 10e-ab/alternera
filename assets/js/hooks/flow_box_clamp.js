// A box beside the flow's Pipeline card or a Script step's callees on its
// card (`ClampBox.clamp_box/1`) holds its rows at a set height. This hook
// says whether they overflow it, as `data-overflows` on the box, and CSS
// shows Show more only then. Show more itself is a JS command that toggles
// `data-expanded`, which LiveView keeps across patches; the hook mirrors it
// to the button's `aria-expanded`.
//
// The cut rows stay focusable, so focus moving into one below the cut
// opens the box: a keyboard user never lands on a row out of sight. It is set through
// this.js(), which LiveView keeps across patches like the JS command.
//
// The rows' height is watched with a ResizeObserver on their inner wrapper:
// it changes without a patch of the box (a font loading, a nested toggle),
// and its height is the rows' whole height whether or not the box clamps.

const SLACK_PX = 24;

// The custom property is a length as written (`6rem`), not resolved.
function toPixels(value) {
  const n = parseFloat(value) || 0;
  if (/rem\s*$/.test(value)) {
    return n * parseFloat(getComputedStyle(document.documentElement).fontSize);
  }
  return n;
}

function sync(el) {
  const inner = el.querySelector("[data-clamp-inner]");
  if (!inner) return;
  const limit = toPixels(getComputedStyle(el).getPropertyValue("--alternera-clamp-max"));
  // A list only a row past the limit shows whole: cutting it would hide
  // less than the Show more line takes.
  const overflows = limit > 0 && inner.scrollHeight > limit + SLACK_PX;
  el.toggleAttribute("data-overflows", overflows);
}

const FlowBoxClamp = {
  mounted() {
    this.observer = new ResizeObserver(() => sync(this.el));
    this.expanded = new MutationObserver(() => this.syncExpanded());
    this.expanded.observe(this.el, { attributes: true, attributeFilter: ["data-expanded"] });
    this.onFocusIn = (e) => {
      if (e.target.closest("[data-flow-clamp-toggle]")) return;
      if (!this.el.hasAttribute("data-overflows") || this.el.hasAttribute("data-expanded")) return;
      const content = this.el.querySelector(".alternera-flow-clamp-content");
      if (e.target.getBoundingClientRect().bottom > content.getBoundingClientRect().bottom) {
        this.js().setAttribute(this.el, "data-expanded", "true");
      }
    };
    this.el.addEventListener("focusin", this.onFocusIn);
    this.watch();
    sync(this.el);
    this.syncExpanded();
  },
  updated() {
    this.watch();
    sync(this.el);
    this.syncExpanded();
  },
  destroyed() {
    this.observer?.disconnect();
    this.expanded?.disconnect();
    this.el.removeEventListener("focusin", this.onFocusIn);
  },
  watch() {
    const inner = this.el.querySelector("[data-clamp-inner]");
    if (inner === this.watched) return;
    this.observer.disconnect();
    if (inner) this.observer.observe(inner);
    this.watched = inner;
  },
  syncExpanded() {
    const toggle = this.el.querySelector(":scope > [data-flow-clamp-toggle]");
    if (!toggle) return;
    const value = this.el.hasAttribute("data-expanded") ? "true" : "false";
    if (toggle.getAttribute("aria-expanded") !== value) {
      this.js().setAttribute(toggle, "aria-expanded", value);
    }
  },
};

export default FlowBoxClamp;
