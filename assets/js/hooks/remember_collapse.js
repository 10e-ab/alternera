// RememberCollapse: remembers per browser whether a client-side toggle is
// open or closed, and puts it back when the toggle is drawn. On the button
// of a client-mode details_subsection/1 with `remember`
// (alternera_details_view.ex; the pipeline editor's preview sections) and of
// PipelinesLive.Editor.disclosure/1 with `remember` (a step editor's Help).
//
// The toggle itself stays the button's own JS command (phx-click: toggles
// of the content, the chevron and aria-expanded). Those operations are
// sticky: LiveView keeps them across patches, so a toggle that re-renders on
// every change stays as it was left. This hook only stores the state after a
// click and, on mount, replays the same command when the stored state
// differs from the rendered one, so button, chevron and content agree.
//
// localStorage[data-remember] is "open" or "closed"; nothing stored (or no
// storage) keeps the toggle as rendered.

function read(key) {
  try {
    return localStorage.getItem(key);
  } catch (err) {
    console.warn("RememberCollapse: could not read", key, err);
    return null;
  }
}

function write(key, value) {
  try {
    localStorage.setItem(key, value);
  } catch (err) {
    console.warn("RememberCollapse: could not store", key, err);
  }
}

function open(el) {
  return el.getAttribute("aria-expanded") === "true";
}

export default {
  mounted() {
    const key = this.el.dataset.remember;
    const stored = read(key);

    if ((stored === "open" || stored === "closed") && (stored === "open") !== open(this.el)) {
      this.js().exec(this.el.getAttribute("phx-click"));
    }

    // This listener runs before LiveView's delegated phx-click handler, so
    // the state is read on the next tick, after the command has flipped
    // aria-expanded.
    this.onClick = () => {
      setTimeout(() => write(key, open(this.el) ? "open" : "closed"), 0);
    };
    this.el.addEventListener("click", this.onClick);
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick);
  },
};
