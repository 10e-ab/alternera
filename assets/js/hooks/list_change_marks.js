// ListChangeMarks: the live Tests and Pipelines lists (spec 061,
// AlterneraProxyWeb.ListChanges). On a container around the list's views.
//
// "list:pulse" {items: [{row, paths}]} — a record another user (or the
// assistant, an import …) changed is on the reloaded page. Every drawn
// element with data-change-row={row} pulses once: the row around it
// ([data-row-id], which a tree leaf carries itself). In a labels tree whose
// group is collapsed the record is not drawn, so the deepest drawn group on
// its path ([data-tree-path], `paths` deepest first) pulses instead.
//
// A row's change dot ([data-change-id]) carries who and when
// (data-change-text "Changed by Bo", data-change-at ISO 8601). Its title is
// set when the pointer reaches it, so the relative time is current without
// a ticking timer. When the pointer leaves, the dot goes and
// "list_change_seen" {id} tells the server; the dot is removed here because
// a stream row is not re-rendered for it. Dots older than five minutes go
// the same way (the server prunes its marks on the same clock).

const PULSE_CLASS = "list-change-pulse";
const PULSE_MS = 2200;
const MARK_TTL_MS = 5 * 60 * 1000;
const SWEEP_MS = 60 * 1000;

function relative(iso) {
  const at = Date.parse(iso);
  if (Number.isNaN(at)) return "";

  const seconds = Math.max(0, Math.round((Date.now() - at) / 1000));
  if (seconds < 5) return "just now";
  if (seconds < 60) return `${seconds} s ago`;
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  return `${Math.round(minutes / 60)} h ago`;
}

function drawn(el) {
  return el && el.getClientRects().length > 0;
}

// The pending class removal of each pulsing element: a second pulse within
// PULSE_MS clears the first one's, which would cut the new animation short.
const pulseTimers = new WeakMap();

function pulse(el) {
  clearTimeout(pulseTimers.get(el));
  el.classList.remove(PULSE_CLASS);
  // Restart the animation when the same row pulses again.
  void el.offsetWidth;
  el.classList.add(PULSE_CLASS);
  pulseTimers.set(
    el,
    setTimeout(() => {
      el.classList.remove(PULSE_CLASS);
      pulseTimers.delete(el);
    }, PULSE_MS)
  );
}

export default {
  mounted() {
    this.handleEvent("list:pulse", ({ items }) => {
      (items || []).forEach(({ row, paths }) => {
        const rows = Array.from(
          this.el.querySelectorAll(`[data-change-row="${CSS.escape(row)}"]`)
        ).filter(drawn);

        if (rows.length > 0) {
          rows.forEach((el) => pulse(el.closest("[data-row-id]") || el));
          return;
        }

        const group = (paths || [])
          .map((path) => this.el.querySelector(`[data-tree-path="${CSS.escape(path)}"]`))
          .find(drawn);

        if (group) pulse(group);
      });
    });

    this.onOver = (event) => {
      const dot = event.target.closest("[data-change-id]");
      if (!dot || !this.el.contains(dot)) return;

      const when = relative(dot.dataset.changeAt);
      dot.title = when ? `${dot.dataset.changeText} · ${when}` : dot.dataset.changeText;
    };

    this.onOut = (event) => {
      const dot = event.target.closest("[data-change-id]");
      if (!dot || dot.contains(event.relatedTarget)) return;

      const id = dot.dataset.changeId;
      dot.remove();
      this.pushEventTo(this.el, "list_change_seen", { id });
    };

    this.sweep = setInterval(() => {
      this.el.querySelectorAll("[data-change-at]").forEach((dot) => {
        if (Date.now() - Date.parse(dot.dataset.changeAt) > MARK_TTL_MS) dot.remove();
      });
    }, SWEEP_MS);

    this.el.addEventListener("pointerover", this.onOver);
    this.el.addEventListener("pointerout", this.onOut);
  },

  destroyed() {
    clearInterval(this.sweep);
    this.el.removeEventListener("pointerover", this.onOver);
    this.el.removeEventListener("pointerout", this.onOut);
  },
};
