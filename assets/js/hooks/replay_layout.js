// The Replay screen's layout, on the grid of its two columns: the divider
// between Request and Response, and the Response column's sections (Headers,
// Body, Pipeline), which fold and share the column by weight. A
// double-click on a handle resets what it moves.
//
// All of it is client-side: no event reaches the server. A patch puts back the
// server's `style` and attributes, so `apply()` writes everything again in
// `mounted()` and `updated()`, and the layout lives here and in `localStorage`,
// the same for every Replay of this viewer. A tab drawn again mounts a new
// hook, which reads it back. Each hook touches only what is under its own grid,
// so two panes do not meet.

export const STORAGE_KEY = "alternera.replay.layout";
export const DEFAULT_REQUEST_PERCENT = 50;
export const MIN_COLUMN_PERCENT = 25;
export const MIN_SECTION_PX = 64;
export const DEFAULT_WEIGHTS = { headers: 2, body: 5, run: 2 };
// The run's steps start folded, as the server draws them: its header row says
// enough. Stored as true or false by section, so opening it is remembered too.
export const DEFAULT_COLLAPSED = { run: true };

export const clampPercent = (percent) =>
  Math.min(100 - MIN_COLUMN_PERCENT, Math.max(MIN_COLUMN_PERCENT, percent));

export const defaultLayout = () => ({
  requestPercent: DEFAULT_REQUEST_PERCENT,
  weights: { ...DEFAULT_WEIGHTS },
  collapsed: { ...DEFAULT_COLLAPSED },
});

// What was stored, kept only where it makes sense: storage is the browser's,
// and an older page's or a hand-edited value must not break the layout.
export const normalizeLayout = (stored) => {
  const layout = defaultLayout();
  if (!stored || typeof stored !== "object") return layout;

  if (Number.isFinite(stored.requestPercent)) {
    layout.requestPercent = clampPercent(stored.requestPercent);
  }

  Object.keys(DEFAULT_WEIGHTS).forEach((name) => {
    const weight = stored.weights?.[name];
    if (Number.isFinite(weight) && weight > 0) layout.weights[name] = weight;
    if (typeof stored.collapsed?.[name] === "boolean") layout.collapsed[name] = stored.collapsed[name];
  });

  return layout;
};

// The request column's percent after a drag of `dx` pixels across `width`.
export const draggedPercent = ({ from, dx, width }) =>
  width > 0 ? clampPercent(from + (dx / width) * 100) : from;

// The two sections' weights after a drag of `dy` pixels: their sum stays, so
// the other sections keep their share, and neither goes under `min` pixels.
export const movedWeights = ({ weights, heights, dy, min = MIN_SECTION_PX }) => {
  const [before, after] = heights;
  const pixels = before + after;
  if (pixels < min * 2) return weights;

  const height = Math.min(pixels - min, Math.max(min, before + dy));
  const total = weights[0] + weights[1];
  const moved = (total * height) / pixels;

  return [moved, total - moved];
};

// The two sections a handle between `before` and `after` (section names in
// order) moves, or null for no handle. Only the handle right after an open
// section is drawn, so a folded one between two open ones leaves a single
// handle, for those two.
export const handlePair = (before, after, collapsed) => {
  const previous = before[before.length - 1];
  if (previous === undefined || collapsed[previous]) return null;

  const next = after.find((name) => !collapsed[name]);
  return next === undefined ? null : [previous, next];
};

const readLayout = () => {
  try {
    return normalizeLayout(JSON.parse(localStorage.getItem(STORAGE_KEY) || "null"));
  } catch (err) {
    console.warn("ReplayLayout: could not read the layout", err);
    return defaultLayout();
  }
};

const writeLayout = (layout) => {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(layout));
  } catch (err) {
    console.warn("ReplayLayout: could not store the layout", err);
  }
};

export default {
  mounted() {
    this.layout = readLayout();

    this.onClick = (event) => this.toggle(event);
    this.onPointerDown = (event) => this.dragStart(event);
    this.onDoubleClick = (event) => this.reset(event);
    this.onPointerMove = (event) => this.dragMove(event);
    this.onPointerUp = () => this.dragEnd();

    this.el.addEventListener("click", this.onClick);
    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("dblclick", this.onDoubleClick);

    this.apply();
  },

  updated() {
    this.apply();
  },

  destroyed() {
    this.dragEnd();
  },

  sections() {
    return Array.from(this.el.querySelectorAll("[data-replay-section]"));
  },

  apply() {
    const { requestPercent, weights, collapsed } = this.layout;
    this.el.style.setProperty("--replay-request-share", String(requestPercent));

    const sections = this.sections();
    sections.forEach((section) => this.applySection(section, weights, collapsed));

    const names = sections.map((section) => section.dataset.replaySection);
    this.el.querySelectorAll('[data-replay-resize="section"]').forEach((handle) => {
      const count = sections.filter(
        (section) => section.compareDocumentPosition(handle) & Node.DOCUMENT_POSITION_FOLLOWING,
      ).length;
      const pair = handlePair(names.slice(0, count), names.slice(count), collapsed);

      handle.hidden = pair === null;
      handle.pair = pair;
    });
  },

  applySection(section, weights, collapsed) {
    const name = section.dataset.replaySection;
    const open = !collapsed[name];

    section.toggleAttribute("data-collapsed", !open);
    section.style.flex = open ? `${weights[name]} 1 0` : "";

    const toggle = section.querySelector("[data-section-toggle]");
    if (!toggle) return;

    toggle.setAttribute("aria-expanded", String(open));
    toggle.querySelector(".alternera-chevron")?.toggleAttribute("data-open", open);
  },

  toggle(event) {
    const toggle = event.target.closest("[data-section-toggle]");
    if (!toggle) return;

    const name = toggle.closest("[data-replay-section]").dataset.replaySection;
    this.layout.collapsed[name] = !this.layout.collapsed[name];

    this.apply();
    writeLayout(this.layout);
  },

  section(name) {
    return this.el.querySelector(`[data-replay-section="${name}"]`);
  },

  dragStart(event) {
    const handle = event.button === 0 && event.target.closest("[data-replay-resize]");
    if (!handle) return;

    event.preventDefault();
    this.drag = this.dragFrom(handle, event);

    // The pointer stays the handle's over the response body, and over a frame
    // in it, and with `user-select` off the drag selects nothing.
    handle.setPointerCapture?.(event.pointerId);
    handle.setAttribute("data-dragging", "true");
    const column = handle.dataset.replayResize === "column";
    document.body.style.cursor = column ? "col-resize" : "row-resize";
    document.body.style.userSelect = "none";
    document.body.style.webkitUserSelect = "none";

    window.addEventListener("pointermove", this.onPointerMove);
    window.addEventListener("pointerup", this.onPointerUp);
    window.addEventListener("pointercancel", this.onPointerUp);
  },

  dragFrom(handle, event) {
    if (handle.dataset.replayResize === "column") {
      return {
        handle,
        x: event.clientX,
        from: this.layout.requestPercent,
        width: this.el.clientWidth - handle.offsetWidth,
      };
    }

    const pair = handle.pair;
    return {
      handle,
      y: event.clientY,
      pair,
      weights: pair.map((name) => this.layout.weights[name]),
      heights: pair.map((name) => this.section(name).offsetHeight),
    };
  },

  dragMove(event) {
    const { drag } = this;
    if (!drag) return;

    if (drag.pair) {
      const moved = movedWeights({ ...drag, dy: event.clientY - drag.y });
      drag.pair.forEach((name, index) => (this.layout.weights[name] = moved[index]));
    } else {
      this.layout.requestPercent = draggedPercent({ ...drag, dx: event.clientX - drag.x });
    }

    this.apply();
  },

  dragEnd() {
    if (!this.drag) return;

    this.drag.handle.removeAttribute("data-dragging");
    this.drag = null;
    document.body.style.cursor = "";
    document.body.style.userSelect = "";
    document.body.style.webkitUserSelect = "";

    window.removeEventListener("pointermove", this.onPointerMove);
    window.removeEventListener("pointerup", this.onPointerUp);
    window.removeEventListener("pointercancel", this.onPointerUp);

    writeLayout(this.layout);
  },

  reset(event) {
    const handle = event.target.closest("[data-replay-resize]");
    if (!handle) return;

    if (handle.dataset.replayResize === "column") {
      this.layout.requestPercent = DEFAULT_REQUEST_PERCENT;
    } else {
      (handle.pair || []).forEach((name) => (this.layout.weights[name] = DEFAULT_WEIGHTS[name]));
    }

    this.apply();
    writeLayout(this.layout);
  },
};
