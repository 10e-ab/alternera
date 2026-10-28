// FlowCanvas: the pipeline flow view's canvas (PipelinesLive.Flow).
//
// The server renders the nodes with nested flexbox; everything about how
// they are looked at is the browser's alone and never reaches the server:
//
//   * pan: drag the viewport (mouse, pen or one finger);
//   * zoom: Ctrl/Cmd + wheel or a trackpad pinch (which arrives as a
//     ctrl wheel), towards the pointer; a plain wheel scrolls the page;
//   * buttons [data-flow-action]: zoom-in, zoom-out, reset (100%), fit,
//     fullscreen (the Fullscreen API on the hook element, Esc leaves);
//   * keys while the viewport has focus: + - 0 f, arrows pan;
//   * orientation [data-flow-orientation]: data-orientation on the hook
//     element, remembered per browser in localStorage.
//
// A patch from the server (a save of the pipeline redraws it, a click
// opens the drawer) re-renders data-orientation and the world's style, so
// updated() puts the view back as it was. A click on a [data-flow-node]
// that did not end a drag pushes "select_node" with its path to whoever
// owns the canvas (the flow page, or the Workbench's flow tab component);
// "flow-deselect" and "flow-refit" come back from it.

const STORAGE_KEY = "pipeline-flow-orientation";
const MIN_SCALE = 0.2;
const MAX_SCALE = 2.5;
// How far fit() zooms a small flow in, and the share of the viewport it
// then fills (so a zoomed-in flow keeps a margin).
const FIT_MAX_SCALE = 1.5;
const FIT_MARGIN = 0.9;
const STEP = 1.2;
const DRAG_THRESHOLD = 4;

function readOrientation() {
  try {
    return localStorage.getItem(STORAGE_KEY) === "vertical" ? "vertical" : "horizontal";
  } catch (err) {
    console.warn("FlowCanvas: could not read the orientation", err);
    return "horizontal";
  }
}

function writeOrientation(value) {
  try {
    localStorage.setItem(STORAGE_KEY, value);
  } catch (err) {
    console.warn("FlowCanvas: could not store the orientation", err);
  }
}

export default {
  mounted() {
    this.viewport = this.el.querySelector("[data-flow-viewport]");
    this.scale = 1;
    this.x = 0;
    this.y = 0;
    this.orientation = readOrientation();
    this.selected = null;

    this.onClick = (e) => this.click(e);
    // The viewport can be replaced by a patch (the Preview bar is drawn above
    // it), so its events are taken on the hook element, which stays.
    const inViewport = (handler) => (e) => {
      if (e.target.closest("[data-flow-viewport]") === this.viewport) handler(e);
    };
    this.onPointerDown = inViewport((e) => this.pointerDown(e));
    this.onPointerMove = (e) => this.pointerMove(e);
    this.onPointerUp = (e) => this.pointerUp(e);
    this.onWheel = inViewport((e) => this.wheel(e));
    this.onKey = inViewport((e) => this.key(e));
    this.onFullscreen = () => this.fullscreenChanged();

    this.el.addEventListener("click", this.onClick);
    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("wheel", this.onWheel, { passive: false });
    this.el.addEventListener("keydown", this.onKey);
    document.addEventListener("fullscreenchange", this.onFullscreen);

    this.handleEvent("flow-deselect", () => {
      this.selected = null;
      this.markSelected();
    });
    // The wrappers were drawn or hidden: the flow changed size.
    this.handleEvent("flow-refit", () => requestAnimationFrame(() => this.fit()));

    this.applyOrientation();
    this.fit();
  },

  updated() {
    this.viewport = this.el.querySelector("[data-flow-viewport]");
    this.applyOrientation();
    this.apply();
    this.markSelected();
  },

  destroyed() {
    document.removeEventListener("fullscreenchange", this.onFullscreen);
    window.removeEventListener("pointermove", this.onPointerMove);
    window.removeEventListener("pointerup", this.onPointerUp);
  },

  world() {
    return this.el.querySelector("[data-flow-world]");
  },

  apply() {
    const world = this.world();
    if (world) world.style.transform = `translate(${this.x}px, ${this.y}px) scale(${this.scale})`;
    const label = this.el.querySelector("[data-flow-zoom-label]");
    if (label) label.textContent = `${Math.round(this.scale * 100)}%`;
  },

  applyOrientation() {
    this.el.setAttribute("data-orientation", this.orientation);
    this.el.querySelectorAll("[data-flow-orientation]").forEach((button) => {
      const on = button.dataset.flowOrientation === this.orientation;
      button.setAttribute("aria-checked", on ? "true" : "false");
    });
  },

  // Zooms by `factor` keeping the point (px, py) of the viewport still;
  // the viewport's centre when none is given.
  zoom(factor, px, py) {
    const rect = this.viewport.getBoundingClientRect();
    const cx = px ?? rect.width / 2;
    const cy = py ?? rect.height / 2;
    const scale = Math.min(MAX_SCALE, Math.max(MIN_SCALE, this.scale * factor));
    const ratio = scale / this.scale;
    this.x = cx - (cx - this.x) * ratio;
    this.y = cy - (cy - this.y) * ratio;
    this.scale = scale;
    this.apply();
  },

  // Scales the whole flow into the viewport and centres it: a flow that
  // has room is zoomed in, up to FIT_MAX_SCALE with a margin around it.
  // The world's own size is read untransformed.
  fit() {
    const world = this.world();
    if (!world) return;
    const rect = this.viewport.getBoundingClientRect();
    const width = world.offsetWidth;
    const height = world.offsetHeight;
    if (!width || !height) return;
    const room = Math.min(rect.width / width, rect.height / height);
    this.scale =
      room > 1 ? Math.min(FIT_MAX_SCALE, Math.max(1, room * FIT_MARGIN)) : Math.max(MIN_SCALE, room);
    this.x = Math.max(0, (rect.width - width * this.scale) / 2);
    this.y = Math.max(0, (rect.height - height * this.scale) / 2);
    this.apply();
  },

  reset() {
    this.scale = 1;
    this.x = 0;
    this.y = 0;
    this.apply();
  },

  toggleFullscreen() {
    if (document.fullscreenElement === this.el) {
      document.exitFullscreen().catch((err) => console.warn("FlowCanvas: exit fullscreen", err));
    } else if (this.el.requestFullscreen) {
      this.el.requestFullscreen().catch((err) => console.warn("FlowCanvas: fullscreen refused", err));
    }
  },

  fullscreenChanged() {
    const label = this.el.querySelector("[data-flow-fullscreen-label]");
    if (label) label.textContent = document.fullscreenElement === this.el ? "Exit fullscreen" : "Fullscreen";
    // The viewport changed size; fit once it has been laid out.
    requestAnimationFrame(() => this.fit());
  },

  click(e) {
    const action = e.target.closest("[data-flow-action]");
    if (action && this.el.contains(action)) {
      switch (action.dataset.flowAction) {
        case "zoom-in":
          return this.zoom(STEP);
        case "zoom-out":
          return this.zoom(1 / STEP);
        case "reset":
          return this.reset();
        case "fit":
          return this.fit();
        case "fullscreen":
          return this.toggleFullscreen();
      }
    }

    const orientation = e.target.closest("[data-flow-orientation]");
    if (orientation) {
      this.orientation = orientation.dataset.flowOrientation;
      writeOrientation(this.orientation);
      this.applyOrientation();
      requestAnimationFrame(() => this.fit());
      return;
    }

    const node = e.target.closest("[data-flow-node]");
    if (node && !this.dragged) {
      this.selected = node.dataset.flowNode;
      this.markSelected();
      this.pushEventTo(this.el, "select_node", { path: this.selected });
    }
  },

  markSelected() {
    this.el.querySelectorAll("[data-flow-node][data-selected]").forEach((n) => n.removeAttribute("data-selected"));
    if (!this.selected) return;
    const node = this.el.querySelector(`[data-flow-node="${CSS.escape(this.selected)}"]`);
    if (node) node.setAttribute("data-selected", "");
  },

  pointerDown(e) {
    if (e.button !== 0) return;
    this.drag = { x: e.clientX, y: e.clientY, ox: this.x, oy: this.y };
    this.dragged = false;
    window.addEventListener("pointermove", this.onPointerMove);
    window.addEventListener("pointerup", this.onPointerUp);
  },

  pointerMove(e) {
    if (!this.drag) return;
    const dx = e.clientX - this.drag.x;
    const dy = e.clientY - this.drag.y;
    if (!this.dragged && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
    this.dragged = true;
    this.viewport.setAttribute("data-dragging", "");
    this.x = this.drag.ox + dx;
    this.y = this.drag.oy + dy;
    this.apply();
  },

  pointerUp() {
    this.drag = null;
    this.viewport.removeAttribute("data-dragging");
    window.removeEventListener("pointermove", this.onPointerMove);
    window.removeEventListener("pointerup", this.onPointerUp);
    // The click that ends a drag comes after pointerup; let it see `dragged`.
    setTimeout(() => (this.dragged = false), 0);
  },

  wheel(e) {
    if (!(e.ctrlKey || e.metaKey)) return;
    e.preventDefault();
    const rect = this.viewport.getBoundingClientRect();
    const factor = Math.exp(-e.deltaY * 0.0025);
    this.zoom(factor, e.clientX - rect.left, e.clientY - rect.top);
  },

  key(e) {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const pan = 60;
    switch (e.key) {
      case "+":
      case "=":
        this.zoom(STEP);
        break;
      case "-":
        this.zoom(1 / STEP);
        break;
      case "0":
        this.reset();
        break;
      case "f":
      case "F":
        this.fit();
        break;
      case "ArrowLeft":
        this.x += pan;
        this.apply();
        break;
      case "ArrowRight":
        this.x -= pan;
        this.apply();
        break;
      case "ArrowUp":
        this.y += pan;
        this.apply();
        break;
      case "ArrowDown":
        this.y -= pan;
        this.apply();
        break;
      default:
        return;
    }
    e.preventDefault();
  },
};
