import { loadSeenMarks, saveSeenMarks } from "./editing_focus";
import { detailsRoom, foldedAfter, visibleRight } from "../flow_details";
import { clampDrag, nearestCorner, nextCorner, readCorner, writeCorner } from "../flow_toolbar";

// FlowCanvas: the pipeline flow view's canvas (PipelinesLive.Flow), and the
// test editor's (TestsLive.Editor.FlowMode), which keeps the address itself.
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
//   * side panels [data-flow-resize]: drag a panel's inner edge, or the
//     arrow keys on it, double-click for the default width. The width is
//     a --flow-*-width property on the hook element, or on the test
//     editor's [data-flow-widths] that also holds its form (the panels'
//     CSS reads it), kept out of patches and remembered per browser in
//     localStorage.
//   * the details right of the canvas: data-details-room on the hook element
//     says whether they have room beside it (flow_details.js). Where they
//     have not, [data-flow-details-toggle] opens them over it and folds
//     them (data-details-folded); a pick opens them, as does a click on what
//     picks the same thing again ([data-flow-opens-details]).
//   * the toolbar over the canvas [data-flow-toolbar]: its handle
//     ([data-flow-toolbar-grip]) drags it to a corner, a click or Enter
//     moves it to the next; data-corner on it, remembered per browser
//     (flow_toolbar.js). It is inside the viewport, but a press, a drag or a
//     key on it is its own, never the canvas's.
//   * controls outside the hook element, in a [data-flow-controls-for]
//     naming this canvas: the page's bar holds the layout switch.
//   * orientation [data-flow-orientation]: data-orientation on the hook
//     element, remembered per browser in localStorage. The other two
//     layouts, Parallel and Text ([data-flow-layout], the editor's cards
//     or its text), are the server's: data-layout on the hook element says
//     which is drawn, and Horizontal or Vertical picked while one is
//     pushes "flow_layout" back to the canvas. The controls are not
//     patched, so the hook marks the picked one.
//   * the address: the layout drawn is the address's ?pipeline_layout=
//     (horizontal, vertical, parallel or text), one of the parameters the
//     app carries from page to page, so a reload, the next pipeline and
//     the way back open it again. data-sync-url says how it is kept: on
//     the flow page ("page") the hook asks the page to patch it in
//     ("flow_url_layout"), which keeps the page's current_uri and so the
//     navbar's links in step; in the Workbench ("browser") it writes the
//     browser's address, the page's under the Workbench, with
//     history.replaceState. The server reads it when the flow opens
//     (Parallel and Text) and hands Horizontal or Vertical over as
//     data-url-orientation, which wins over the remembered one.
//     The tab shown is carried the same way, as ?pipeline_tab= (none for
//     Configuration): the flow page patches it itself, and in the
//     Workbench the hook writes data-pipeline-tab to the address
//     (syncTab), in every layout: this hook sits on the flow's root.
//
// The Workbench draws only the tab shown, so changing tabs unmounts the
// hook: a view the user moved is kept in `views`, by pipeline and
// orientation, until the page goes away, and comes back at mounted(). A
// view left as fitted, or Fit pressed, keeps nothing: the next mount fits.
//
// The flow fits its viewport until the user moves the view: a ResizeObserver
// on the viewport and the world refits when either changes size, whether a
// tab's panes or columns moved or the server drew a wider flow. While a step
// is picked, the panel beside it narrows the viewport, and the view pans to
// keep the step in sight instead (reveal).
//
// A patch from the server (a save of the pipeline redraws it, a click
// opens the drawer) re-renders data-orientation and the world's style, so
// updated() puts the view back as it was. A click on a [data-flow-node]
// that did not end a drag pushes "select_node" with its path to whoever
// owns the canvas (the flow page, or the Workbench's flow tab component);
// "flow-deselect" and "flow-refit" come back from it. The server's own
// pick (a step just added or moved) comes as data-flow-selected.
//
// In edit mode (data-editing on the hook element) a [data-flow-draggable]
// node is not a handle for panning: dragging it past the threshold picks
// it up (a ghost follows the pointer, data-moving on the hook element
// grows the places), and letting go over a [data-flow-slot] pushes
// "flow_move" with the node's path and the place's list and index
// (PipelinesLive.FlowEditing.move/5). Escape, or letting go anywhere
// else, puts it down where it was.
//
// A choice's branch moves the same way by its [data-flow-branch-handle]:
// dragged onto another branch of the same choice (a lane with the same
// data-flow-branch-of), it pushes "flow_move_branch" with the choice's
// path and the two branches' places.

// An opener's bracket to its Close ([data-flow-pair-line], drawn into
// [data-flow-pair-svg]): the server names the two ends' paths and the
// bracket's level, the pairs inside it; the hook measures the two cards in
// the world's own, untransformed coordinates, so the lines pan and zoom
// with the world. Horizontal: up from the top of the opener's card to a
// line above its row, across, and down into the Close's. Vertical: the
// same out of the cards' left edges, left of the column. Level 0 runs
// closest to the row, each level further out by PAIR_STEP (the row's
// margin leaves that room). A card not on the canvas (in a closed Call,
// hidden) draws nothing for its pair.
const SVG_NS = "http://www.w3.org/2000/svg";
const PAIR_GAP = 10;
const PAIR_STEP = 14;
const PAIR_RADIUS = 6;

const STORAGE_KEY = "pipeline-flow-orientation";

// Whether the results strip under the canvas is folded to its first row.
const RESULTS_FOLDED_KEY = "pipeline-flow-results-folded";

function readResultsFolded() {
  try {
    return localStorage.getItem(RESULTS_FOLDED_KEY) === "true";
  } catch (err) {
    console.warn("FlowCanvas: could not read whether the results are folded", err);
    return false;
  }
}

function writeResultsFolded(folded) {
  try {
    localStorage.setItem(RESULTS_FOLDED_KEY, String(folded));
  } catch (err) {
    console.warn("FlowCanvas: could not remember whether the results are folded", err);
  }
}

// Whether the Summary beside the canvas (a Workbench tab's) is folded to a
// strip: by the user's last word on Configuration and on the other tabs, which
// have a list of their own there; until then only where there is room.
const SUMMARY_FOLDED_KEY = "pipeline-flow-summary-folded";
const SUMMARY_ROOM = 1280;

function readSummaryFolded(place) {
  try {
    const value = localStorage.getItem(`${SUMMARY_FOLDED_KEY}-${place}`);
    return value === null ? null : value === "true";
  } catch (err) {
    console.warn("FlowCanvas: could not read whether the Summary is folded", err);
    return null;
  }
}

function writeSummaryFolded(place, folded) {
  try {
    localStorage.setItem(`${SUMMARY_FOLDED_KEY}-${place}`, String(folded));
  } catch (err) {
    console.warn("FlowCanvas: could not remember whether the Summary is folded", err);
  }
}

// The layouts that draw the pipeline editor in place of the canvas.
function editorLayout(layout) {
  return layout === "parallel" || layout === "text";
}
// The largest size the user gave a step's live result
// (`data-flow-result`) by its corner: the card fits what it shows up to
// it, after every patch, on the next step's result and next time.
const RESULT_SIZE_KEY = "pipeline-flow-result-size";

function readResultSize() {
  try {
    const value = JSON.parse(localStorage.getItem(RESULT_SIZE_KEY) || "null");
    return value && value.w > 0 && value.h > 0 ? value : null;
  } catch (err) {
    console.warn("FlowCanvas: could not read the result size", err);
    return null;
  }
}

function writeResultSize(size) {
  try {
    localStorage.setItem(RESULT_SIZE_KEY, JSON.stringify(size));
  } catch (err) {
    console.warn("FlowCanvas: could not store the result size", err);
  }
}
// The side panels' widths the user dragged to, in px, by panel: a panel
// keeps its width on every tab and pipeline. A panel stays wide enough to
// read and leaves the canvas room.
const PANEL_WIDTHS_KEY = "pipeline-flow-panel-widths";
const MIN_PANEL_WIDTH = 200;
const MIN_CANVAS_WIDTH = 240;
const PANEL_KEY_STEP = 20;

function readPanelWidths() {
  try {
    const value = JSON.parse(localStorage.getItem(PANEL_WIDTHS_KEY) || "null");
    return value && typeof value === "object" ? value : {};
  } catch (err) {
    console.warn("FlowCanvas: could not read the panel widths", err);
    return {};
  }
}

function writePanelWidths(widths) {
  try {
    localStorage.setItem(PANEL_WIDTHS_KEY, JSON.stringify(widths));
  } catch (err) {
    console.warn("FlowCanvas: could not store the panel widths", err);
  }
}

const MIN_SCALE = 0.2;
const MAX_SCALE = 2.5;
// How far fit() zooms a small flow in, and the share of the viewport it
// then fills (so a zoomed-in flow keeps a margin).
const FIT_MAX_SCALE = 1.5;
const FIT_MARGIN = 0.9;
const STEP = 1.2;
const DRAG_THRESHOLD = 4;

// The room reveal() leaves around a node.
const REVEAL_MARGIN = 24;

const views = new Map();

// How far to shift a box from `start` to `end` to bring it inside `from`
// to `to` on one axis; its start wins when it is too long to fit.
function panBy(start, end, from, to) {
  if (start < from + REVEAL_MARGIN) return from + REVEAL_MARGIN - start;
  if (end > to - REVEAL_MARGIN) {
    return Math.max(to - REVEAL_MARGIN - end, from + REVEAL_MARGIN - start);
  }
  return 0;
}

function readOrientation() {
  try {
    return localStorage.getItem(STORAGE_KEY) === "vertical" ? "vertical" : "horizontal";
  } catch (err) {
    console.warn("FlowCanvas: could not read the orientation", err);
    return "horizontal";
  }
}

// An orientation the URL named (data-url-orientation), or null.
function urlOrientation(value) {
  return value === "horizontal" || value === "vertical" ? value : null;
}

function writeOrientation(value) {
  try {
    localStorage.setItem(STORAGE_KEY, value);
  } catch (err) {
    console.warn("FlowCanvas: could not store the orientation", err);
  }
}

export default {
  // What an agent changed and this browser's user has seen, kept across
  // visits as on the cards (EditingFocus): the pipeline's flow only, the
  // test's canvas sits in a form whose EditingFocus does it.
  mountSeenMarks() {
    if (!this.el.dataset.flowView) return;
    this.onMarkSeen = (event) => {
      const button = event.target.closest && event.target.closest("[data-mark-seen]");
      if (button) saveSeenMarks(button.dataset.markSeen.split("|"));
    };
    this.el.addEventListener("click", this.onMarkSeen);
    const seenBefore = Array.from(loadSeenMarks());
    if (seenBefore.length > 0) this.pushEventTo(this.el, "editing_mark_seen", { keys: seenBefore });
  },

  mounted() {
    this.mountSeenMarks();
    this.viewport = this.el.querySelector("[data-flow-viewport]");
    this.testEditing = this.el.dataset.testEditing || null;
    this.scale = 1;
    this.x = 0;
    this.y = 0;
    this.moved = false;
    this.orientation = urlOrientation(this.el.dataset.urlOrientation) || readOrientation();
    this.selected = null;
    this.resultSize = readResultSize();
    // A resize ends with the pointer let go anywhere: the size the drag
    // left (as an inline width or height; a click leaves none) is the
    // result's largest from now on.
    this.onResultResized = () => {
      window.removeEventListener("pointerup", this.onResultResized);
      const result = this.el.querySelector("[data-flow-result]");
      if (!result || !(result.style.width || result.style.height)) return;
      this.resultSize = { w: result.offsetWidth, h: result.offsetHeight };
      writeResultSize(this.resultSize);
      this.applyResultSize();
    };

    this.widthsEl = this.el.closest("[data-flow-widths]") || this.el;
    this.js().ignoreAttributes(this.widthsEl, ["style"]);
    this.panelWidths = readPanelWidths();
    Object.entries(this.panelWidths).forEach(([panel, width]) => this.setPanelWidth(panel, width));
    this.onResizeDown = (e) => this.resizeDown(e);
    this.onResizeMove = (e) => this.resizeMove(e);
    this.onResizeUp = () => this.resizeUp();
    this.onResizeKey = (e) => this.resizeKey(e);
    this.onResizeReset = (e) => this.resizeReset(e);

    this.onClick = (e) => this.click(e);
    // The viewport can be replaced by a patch (the Preview bar is drawn above
    // it), so its events are taken on the hook element, which stays.
    const inViewport = (handler) => (e) => {
      if (e.target.closest("[data-flow-toolbar]")) return;
      if (e.target.closest("[data-flow-viewport]") === this.viewport) handler(e);
    };
    this.onPointerDown = inViewport((e) => this.pointerDown(e));
    this.onPointerMove = (e) => this.pointerMove(e);
    this.onPointerUp = (e) => this.pointerUp(e);
    this.onWheel = inViewport((e) => this.wheel(e));
    this.onKey = inViewport((e) => this.key(e));
    this.onFullscreen = () => this.fullscreenChanged();
    this.onMoveKey = (e) => {
      if (e.key === "Escape" && this.move) {
        e.preventDefault();
        e.stopPropagation();
        this.endMove(false);
      }
    };

    this.corner = readCorner(window.localStorage);
    this.resultsFolded = readResultsFolded();
    this.summaryFolded = { configuration: readSummaryFolded("configuration"), other: readSummaryFolded("other") };
    this.detailsPick = this.pickShown();
    this.detailsFolded = !this.detailsPick;
    this.onResultsToggle = (e) => {
      if (e.target.closest("[data-flow-details-toggle]")) {
        this.foldDetails(!this.detailsFolded);
        return;
      }
      if (e.target.closest("[data-flow-summary-toggle]")) {
        const place = this.summaryPlace();
        this.summaryFolded[place] = !this.isSummaryFolded();
        writeSummaryFolded(place, this.summaryFolded[place]);
        this.applySummaryFold();
        return;
      }
      if (!e.target.closest("[data-flow-results-toggle]")) return;
      this.resultsFolded = !this.resultsFolded;
      writeResultsFolded(this.resultsFolded);
      this.applyResultsFold();
    };
    this.el.addEventListener("click", this.onResultsToggle);
    this.onToolbarDown = (e) => this.toolbarDown(e);
    this.onToolbarMove = (e) => this.toolbarMove(e);
    this.onToolbarUp = () => this.toolbarUp();

    this.el.addEventListener("click", this.onClick);
    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("pointerdown", this.onToolbarDown);
    this.el.addEventListener("pointerdown", this.onResizeDown);
    this.el.addEventListener("keydown", this.onResizeKey);
    this.el.addEventListener("dblclick", this.onResizeReset);
    this.el.addEventListener("wheel", this.onWheel, { passive: false });
    this.el.addEventListener("keydown", this.onKey);
    document.addEventListener("fullscreenchange", this.onFullscreen);
    // Controls drawn outside the hook element
    // (`[data-flow-controls-for]` naming this canvas: the page's bar's, the
    // test editor's).
    this.onOuterClick = (e) => {
      const opener = e.target.closest("[data-flow-opens-details]");
      if (opener && opener.dataset.flowOpensDetails === this.el.id) this.foldDetails(false);
      const outer = e.target.closest("[data-flow-controls-for]");
      if (outer && outer.dataset.flowControlsFor === this.el.id && !this.el.contains(outer)) this.control(e);
    };
    document.addEventListener("click", this.onOuterClick);

    this.handleEvent("flow-deselect", () => {
      this.selected = null;
      this.markSelected();
    });
    // The wrappers were drawn or hidden: the flow changed size.
    this.handleEvent("flow-refit", () => requestAnimationFrame(() => this.fit()));

    this.layout = this.el.dataset.layout;
    this.applyCorner();
    this.applyResultsFold();
    this.applySummaryFold();
    this.applyDetails();
    this.applyOrientation();
    this.applyResultSize();
    this.syncResizeValues();
    if (!this.restoreView()) this.fit();

    // The flow keeps fitting its viewport as either changes size (see the
    // top), once layout has settled.
    this.sized = new ResizeObserver(() => {
      cancelAnimationFrame(this.sizedFrame);
      this.sizedFrame = requestAnimationFrame(() => this.sizeChanged());
    });
    this.observeSizes();

    // The rows that stick at the top (`.alternera-flow-top`) grow and
    // shrink with the tab (the Preview bar, the edit bar, the test bar):
    // the editor's sticky headers in Parallel and Text stack under their
    // height.
    this.topSized = new ResizeObserver(() => {
      if (this.top) {
        this.widthsEl.style.setProperty("--alternera-flow-top-height", `${this.top.offsetHeight}px`);
      }
    });
    this.observeTop();
  },

  // The top rows observed, again when a patch replaced their element.
  observeTop() {
    const top = this.el.querySelector("[data-flow-top]");
    if (top === this.top) return;
    if (this.top) this.topSized.unobserve(this.top);
    this.top = top;
    if (top) this.topSized.observe(top);
  },

  updated() {
    this.viewport = this.el.querySelector("[data-flow-viewport]");
    const selectedBefore = this.selected;
    this.selected = this.el.dataset.flowSelected || null;
    this.applyCorner();
    this.applyResultsFold();
    this.applySummaryFold();
    const pick = this.pickShown();
    this.detailsFolded = foldedAfter(this.detailsPick, pick, this.detailsFolded);
    this.detailsPick = pick;
    this.applyDetails();
    this.applyOrientation();
    this.apply();
    this.observeSizes();
    this.observeTop();
    if (this.selected && this.selected !== selectedBefore) requestAnimationFrame(() => this.reveal());
    // Editing a test opens the right column, which narrows the canvas.
    const testEditing = this.el.dataset.testEditing || null;
    if (testEditing !== this.testEditing) {
      this.testEditing = testEditing;
      requestAnimationFrame(() => this.fit());
    }
    this.markSelected();
    this.applyResultSize();
    this.syncResizeValues();
    // Back from Parallel: the canvas was hidden, so it is fitted now, unless
    // the user had moved it.
    const layout = this.el.dataset.layout;
    if (editorLayout(this.layout) && !editorLayout(layout) && !this.moved) {
      requestAnimationFrame(() => this.fit());
    }
    this.layout = layout;
  },

  destroyed() {
    if (this.onMarkSeen) this.el.removeEventListener("click", this.onMarkSeen);
    this.el.removeEventListener("click", this.onResultsToggle);
    this.keepView();
    this.sized.disconnect();
    cancelAnimationFrame(this.sizedFrame);
    if (this.topSized) this.topSized.disconnect();
    this.endMove(false);
    this.resizeUp();
    this.toolbarUp();
    window.removeEventListener("pointerup", this.onResultResized);
    document.removeEventListener("fullscreenchange", this.onFullscreen);
    document.removeEventListener("click", this.onOuterClick);
    window.removeEventListener("pointermove", this.onPointerMove);
    window.removeEventListener("pointerup", this.onPointerUp);
  },

  // The server draws the strip unfolded; a patch puts that back.
  applyResultsFold() {
    const strip = this.el.querySelector("[data-flow-results]");
    if (!strip) return;
    const toggle = strip.querySelector("[data-flow-results-toggle]");
    // Nothing under its row to fold.
    const folded = this.resultsFolded && !!toggle;
    strip.toggleAttribute("data-folded", folded);
    if (!toggle) return;
    toggle.setAttribute("aria-expanded", String(!folded));
    const chevron = toggle.querySelector(".alternera-chevron");
    if (chevron) chevron.toggleAttribute("data-open", !folded);
  },

  summaryPlace() {
    return this.el.dataset.pipelineTab ? "other" : "configuration";
  },

  isSummaryFolded() {
    const place = this.summaryPlace();
    return this.summaryFolded[place] ?? (place === "other" || this.el.clientWidth < SUMMARY_ROOM);
  },

  // The server draws the Summary unfolded, as it does the strip.
  applySummaryFold() {
    const rail = this.el.querySelector("[data-flow-summary]");
    if (!rail) return;
    const folded = this.isSummaryFolded();
    rail.toggleAttribute("data-folded", folded);
    const toggle = rail.querySelector("[data-flow-summary-toggle]");
    if (!toggle) return;
    toggle.setAttribute("aria-expanded", String(!folded));
    const chevron = toggle.querySelector(".alternera-chevron");
    if (chevron) chevron.toggleAttribute("data-open", !folded);
  },

  // What the user asked to see in the details, a pick, a test's form or a
  // step of it, by the server's word.
  pickShown() {
    const { testEditing, flowSelected } = this.el.dataset;
    return [testEditing && "test", flowSelected].filter(Boolean).join(" ") || null;
  },

  // The server knows neither, so a patch takes both off.
  applyDetails() {
    this.el.dataset.detailsRoom = detailsRoom(this.el.clientWidth);
    this.el.toggleAttribute("data-details-folded", this.detailsFolded);
    const toggle = this.el.querySelector("[data-flow-details-toggle]");
    if (!toggle) return;
    toggle.setAttribute("aria-expanded", String(!this.detailsFolded));
  },

  foldDetails(folded) {
    if (folded === this.detailsFolded) return;
    this.detailsFolded = folded;
    this.applyDetails();
    if (this.el.dataset.detailsRoom !== "over") return;
    // A CodeMirror editor drawn while hidden measures itself on this.
    window.dispatchEvent(new Event("resize"));
    if (!folded) this.reveal();
  },

  // The details where they lie over the canvas, or null. The two places are
  // app.css's too; flow_summary_test.exs holds the markup to them.
  detailsOver() {
    if (this.el.dataset.detailsRoom !== "over" || this.detailsFolded) return null;
    const panel = this.el.querySelector(
      ".alternera-flow-body > .alternera-flow-details-tabbed, .alternera-flow-body > .contents > .alternera-flow-details",
    );
    return panel && getComputedStyle(panel).position === "absolute" ? panel.getBoundingClientRect() : null;
  },

  // ---- The toolbar over the canvas ----

  // A patch puts the server's markup back, which names no corner and has no
  // drag under way.
  applyCorner() {
    const toolbar = this.el.querySelector("[data-flow-toolbar]");
    if (!toolbar) return;
    toolbar.dataset.corner = this.corner;
    const by = this.toolbarDrag && this.toolbarDrag.by;
    toolbar.style.transform = by ? `translate(${by.x}px, ${by.y}px)` : "";
    toolbar.toggleAttribute("data-dragging", !!by);
  },

  moveToolbar(corner) {
    this.corner = corner;
    writeCorner(window.localStorage, corner);
    this.applyCorner();
  },

  toolbarDown(e) {
    const grip = e.button === 0 && e.target.closest("[data-flow-toolbar-grip]");
    if (!grip) return;
    this.gripMoved = false;
    this.toolbarDrag = {
      x: e.clientX,
      y: e.clientY,
      box: grip.closest("[data-flow-toolbar]").getBoundingClientRect(),
      area: this.viewRect(),
    };
    window.addEventListener("pointermove", this.onToolbarMove);
    window.addEventListener("pointerup", this.onToolbarUp);
    window.addEventListener("pointercancel", this.onToolbarUp);
  },

  toolbarMove(e) {
    const { x, y, box, area } = this.toolbarDrag;
    const dx = e.clientX - x;
    const dy = e.clientY - y;
    if (!this.gripMoved && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
    this.gripMoved = true;
    this.toolbarDrag.by = clampDrag(dx, dy, box, area);
    this.applyCorner();
  },

  toolbarUp() {
    if (!this.toolbarDrag) return;
    const { area, box, by } = this.toolbarDrag;
    this.toolbarDrag = null;
    window.removeEventListener("pointermove", this.onToolbarMove);
    window.removeEventListener("pointerup", this.onToolbarUp);
    window.removeEventListener("pointercancel", this.onToolbarUp);
    if (!by) return;
    // From where the drag began, not from the element: a patch or the
    // toolbar gone with its canvas leaves nothing to measure.
    const { width, height } = box;
    this.moveToolbar(nearestCorner({ left: box.left + by.x, top: box.top + by.y, width, height }, area));
    // The click that ends the drag comes after pointerup, if it comes.
    setTimeout(() => (this.gripMoved = false), 0);
  },

  setPanelWidth(panel, width) {
    this.widthsEl.style.setProperty(`--flow-${panel}-width`, `${width}px`);
  },

  // A focusable separator is a slider to a screen reader: each handle says
  // its panel's width in pixels, from the narrowest the panel may be to the
  // widest the canvas leaves it. The server draws placeholders; a patch puts
  // them back, so updated() calls this again.
  syncResizeValues() {
    this.el.querySelectorAll("[data-flow-resize]").forEach((handle) => {
      const panel = this.resizedPanel(handle);
      if (!panel.el) return;
      const width = panel.el.offsetWidth;
      handle.setAttribute("aria-valuemin", MIN_PANEL_WIDTH);
      handle.setAttribute("aria-valuemax", Math.max(width, this.panelWidthFor(panel, Infinity)));
      handle.setAttribute("aria-valuenow", width);
      handle.setAttribute("aria-valuetext", `${width} pixels wide`);
    });
  },

  // The panel a handle sizes, and its name in the widths: the list before
  // it, the details after it, or the test editor's form after the canvas.
  resizedPanel(handle) {
    if (handle.dataset.flowResize === "form") {
      return { name: "details", el: this.el.nextElementSibling, grows: -1 };
    }
    if (handle.dataset.flowResize === "details") {
      const after = handle.nextElementSibling;
      return {
        name: "details",
        el: after && after.matches(".contents") ? after.querySelector(".alternera-flow-details") : after,
        grows: -1,
      };
    }
    const el = handle.previousElementSibling;
    return { name: el && el.matches(".alternera-flow-tests-list") ? "tests" : "history", el, grows: 1 };
  },

  // The widest the panel can be with the canvas keeping its room, or as
  // wide as it is on a page too narrow for that: only growing is refused.
  panelWidthFor(panel, width) {
    const viewport = this.el.querySelector("[data-flow-viewport]");
    const canvas = viewport ? viewport.offsetWidth : MIN_CANVAS_WIDTH;
    const now = panel.el.offsetWidth;
    return Math.round(Math.max(MIN_PANEL_WIDTH, Math.min(width, Math.max(now, now + canvas - MIN_CANVAS_WIDTH))));
  },

  keepPanelWidth(panel, width) {
    this.panelWidths[panel.name] = width;
    writePanelWidths(this.panelWidths);
    // A CodeMirror editor in the panel measures itself on a window resize.
    window.dispatchEvent(new Event("resize"));
  },

  resizeDown(e) {
    const handle = e.button === 0 && e.target.closest("[data-flow-resize]");
    if (!handle) return;
    e.preventDefault();
    const panel = this.resizedPanel(handle);
    this.resize = { handle, panel, x: e.clientX, from: panel.el.offsetWidth };
    handle.setAttribute("data-dragging", "true");
    document.body.style.cursor = "col-resize";
    document.body.style.userSelect = "none";
    window.addEventListener("pointermove", this.onResizeMove);
    window.addEventListener("pointerup", this.onResizeUp);
    window.addEventListener("pointercancel", this.onResizeUp);
  },

  resizeMove(e) {
    const { panel, x, from } = this.resize;
    this.resize.width = this.panelWidthFor(panel, from + (e.clientX - x) * panel.grows);
    this.setPanelWidth(panel.name, this.resize.width);
    this.syncResizeValues();
  },

  resizeUp() {
    if (!this.resize) return;
    const { handle, panel, width } = this.resize;
    this.resize = null;
    handle.removeAttribute("data-dragging");
    document.body.style.cursor = "";
    document.body.style.userSelect = "";
    window.removeEventListener("pointermove", this.onResizeMove);
    window.removeEventListener("pointerup", this.onResizeUp);
    window.removeEventListener("pointercancel", this.onResizeUp);
    if (width) this.keepPanelWidth(panel, width);
  },

  resizeKey(e) {
    if ((e.key !== "ArrowLeft" && e.key !== "ArrowRight") || !e.target.matches("[data-flow-resize]")) return;
    e.preventDefault();
    const panel = this.resizedPanel(e.target);
    const step = (e.key === "ArrowRight" ? PANEL_KEY_STEP : -PANEL_KEY_STEP) * panel.grows;
    const width = this.panelWidthFor(panel, panel.el.offsetWidth + step);
    this.setPanelWidth(panel.name, width);
    this.keepPanelWidth(panel, width);
    this.syncResizeValues();
  },

  resizeReset(e) {
    const handle = e.target.closest("[data-flow-resize]");
    if (!handle) return;
    const { name } = this.resizedPanel(handle);
    delete this.panelWidths[name];
    writePanelWidths(this.panelWidths);
    this.widthsEl.style.removeProperty(`--flow-${name}-width`);
    this.syncResizeValues();
    window.dispatchEvent(new Event("resize"));
  },

  // A patch redraws the result without the size the user dragged it to:
  // that size is its largest, and a small result stays small. The width
  // and height a drag leaves on it are taken off.
  applyResultSize() {
    const result = this.el.querySelector("[data-flow-result]");
    if (!result || !this.resultSize) return;
    result.style.width = "";
    result.style.height = "";
    result.style.maxWidth = `${this.resultSize.w}px`;
    result.style.maxHeight = `${this.resultSize.h}px`;
  },

  world() {
    return this.el.querySelector("[data-flow-world]");
  },

  // Null for a flow with nothing to go by (a new pipeline) and for the test
  // editor's canvas (data-flow-refit), which opens fitted to its modal.
  viewKey() {
    const pipeline = this.el.dataset.flowView;
    if (!pipeline || "flowRefit" in this.el.dataset) return null;
    return `${pipeline}:${this.orientation}`;
  },

  keepView() {
    const key = this.viewKey();
    if (!key) return;
    if (this.moved) views.set(key, { x: this.x, y: this.y, scale: this.scale });
    else views.delete(key);
  },

  restoreView() {
    const view = views.get(this.viewKey());
    if (!view) return false;
    Object.assign(this, view, { moved: true });
    this.apply();
    return true;
  },

  apply() {
    const world = this.world();
    if (world) world.style.transform = `translate(${this.x}px, ${this.y}px) scale(${this.scale})`;
    const zoom = `${Math.round(this.scale * 100)}%`;
    this.controlEls("[data-flow-zoom-label]").forEach((label) => (label.textContent = zoom));
  },

  applyOrientation() {
    const layout = this.el.dataset.layout;
    const editor = editorLayout(layout);
    this.el.setAttribute("data-orientation", this.orientation);
    this.controlEls("[data-flow-orientation]").forEach((button) => {
      const on = !editor && button.dataset.flowOrientation === this.orientation;
      button.setAttribute("aria-checked", on ? "true" : "false");
    });
    // data-layouts-off: Tests with no test shown, where Parallel and Text
    // (the test's own layouts) have nothing to show. Its value is the
    // tooltip; the button's own title comes back when it clears.
    const off = this.el.dataset.layoutsOff || null;
    this.controlEls("[data-flow-layout]").forEach((button) => {
      button.setAttribute("aria-checked", button.dataset.flowLayout === layout ? "true" : "false");
      if (button.dataset.title === undefined) button.dataset.title = button.title;
      button.disabled = !!off;
      if (off) button.title = off;
      else if (button.dataset.title !== undefined) button.title = button.dataset.title;
    });
    this.syncUrl(editor ? layout : this.orientation);
    this.syncTab();
    this.drawPairLines();
  },

  // See PAIR_STEP at the top.
  drawPairLines() {
    const world = this.world();
    const svg = world && world.querySelector("[data-flow-pair-svg]");
    if (!svg) return;
    svg.replaceChildren();
    // Hidden (Parallel, Text, a History diff): nothing to measure; the
    // patch that shows the canvas again draws them.
    if (!world.offsetWidth) return;
    const origin = world.getBoundingClientRect();
    const scale = origin.width / world.offsetWidth || 1;
    const box = (el) => {
      const r = el.getBoundingClientRect();
      return {
        left: (r.left - origin.left) / scale,
        top: (r.top - origin.top) / scale,
        right: (r.right - origin.left) / scale,
        bottom: (r.bottom - origin.top) / scale,
      };
    };
    const vertical = this.orientation === "vertical";

    world.querySelectorAll("[data-flow-pair-line]").forEach((line) => {
      const from = world.querySelector(`[data-flow-node="${CSS.escape(line.dataset.from)}"]`);
      const to = world.querySelector(`[data-flow-node="${CSS.escape(line.dataset.to)}"]`);
      if (!from || !to || !from.offsetWidth || !to.offsetWidth) return;
      // Before and After are rows of their own: climb to the row that
      // holds both cards.
      let seq = from.closest(".alternera-flow-seq");
      while (seq && !seq.contains(to)) seq = seq.parentElement?.closest(".alternera-flow-seq");
      if (!seq) return;
      const a = box(from);
      const b = box(to);
      const row = box(seq);
      const out = PAIR_GAP + Number(line.dataset.level || 0) * PAIR_STEP;
      const r = PAIR_RADIUS;
      let d, label, ends;

      if (vertical) {
        const x = row.left - out;
        const y1 = (a.top + a.bottom) / 2;
        const y2 = (b.top + b.bottom) / 2;
        d =
          `M ${a.left} ${y1} H ${x + r} Q ${x} ${y1} ${x} ${y1 + r} ` +
          `V ${y2 - r} Q ${x} ${y2} ${x + r} ${y2} H ${b.left}`;
        label = { x, y: (y1 + y2) / 2, rotate: true };
        ends = [
          [a.left, y1],
          [b.left, y2],
        ];
      } else {
        const y = row.top - out;
        const x1 = (a.left + a.right) / 2;
        const x2 = (b.left + b.right) / 2;
        d =
          `M ${x1} ${a.top} V ${y + r} Q ${x1} ${y} ${x1 + r} ${y} ` +
          `H ${x2 - r} Q ${x2} ${y} ${x2} ${y + r} V ${b.top}`;
        label = { x: (x1 + x2) / 2, y, rotate: false };
        ends = [
          [x1, a.top],
          [x2, b.top],
        ];
      }

      const group = document.createElementNS(SVG_NS, "g");
      group.setAttribute("data-pair-line", line.dataset.label || "");
      const path = document.createElementNS(SVG_NS, "path");
      path.setAttribute("class", "alternera-flow-pair-path");
      path.setAttribute("d", d);
      group.appendChild(path);
      ends.forEach(([cx, cy]) => {
        const dot = document.createElementNS(SVG_NS, "circle");
        dot.setAttribute("class", "alternera-flow-pair-end");
        dot.setAttribute("cx", cx);
        dot.setAttribute("cy", cy);
        dot.setAttribute("r", 2.5);
        group.appendChild(dot);
      });
      if (line.dataset.label) {
        const text = document.createElementNS(SVG_NS, "text");
        text.setAttribute("class", "alternera-flow-pair-label");
        text.setAttribute("x", label.x);
        text.setAttribute("y", label.y);
        text.setAttribute("text-anchor", "middle");
        text.setAttribute("dominant-baseline", "central");
        if (label.rotate) text.setAttribute("transform", `rotate(-90 ${label.x} ${label.y})`);
        text.textContent = line.dataset.label;
        group.appendChild(text);
      }
      svg.appendChild(group);
      // The id rides on the line where the line is long enough to carry it.
      const text = group.querySelector("text");
      const span = vertical ? Math.abs(ends[1][1] - ends[0][1]) : Math.abs(ends[1][0] - ends[0][0]);
      if (text && text.getComputedTextLength() + 2 * PAIR_STEP > span) text.remove();
    });
  },

  // The layout drawn as the address's ?pipeline_layout= (see the top).
  syncUrl(layout) {
    const mode = this.el.dataset.syncUrl;
    if (!mode) return;
    const url = new URL(window.location.href);
    if (url.searchParams.get("pipeline_layout") === layout) return;

    if (mode === "page") {
      this.pushEventTo(this.el, "flow_url_layout", { layout });
    } else {
      url.searchParams.set("pipeline_layout", layout);
      window.history.replaceState(window.history.state, "", url);
      window.dispatchEvent(new CustomEvent("workbench:address"));
    }
  },

  // The tab shown as the address's ?pipeline_tab=, and Executions' time
  // range as its time_range, in the Workbench alone
  // (see the top); the flow page's server keeps its own.
  syncTab() {
    // Its own attribute: `data-sync-url` is off while a layout cannot be
    // picked (Executions showing an execution), and the tab, its range and
    // what it previews against are written all the same.
    if (this.el.dataset.syncTab !== "browser") return;
    const tab = this.el.dataset.pipelineTab || null;
    const url = new URL(window.location.href);
    const before = url.search;

    if (tab) url.searchParams.set("pipeline_tab", tab);
    else url.searchParams.delete("pipeline_tab");
    // Executions' time range is the app's: the address's, as the page reads it.
    if (this.el.dataset.timeWindow) {
      Object.entries(JSON.parse(this.el.dataset.timeWindow)).forEach(([name, value]) => {
        if (value) url.searchParams.set(name, value);
        else url.searchParams.delete(name);
      });
    }
    if (url.search === before) return;

    window.history.replaceState(window.history.state, "", url);
    window.dispatchEvent(new CustomEvent("workbench:address"));
  },

  // The viewport's inside, where the world is placed: its box less the
  // border a private pipeline's frame draws (`data-private` in app.css).
  viewRect() {
    const vp = this.viewport;
    const r = vp.getBoundingClientRect();
    const left = r.left + vp.clientLeft;
    const top = r.top + vp.clientTop;
    const width = vp.clientWidth;
    const height = vp.clientHeight;
    return { left, top, width, height, right: left + width, bottom: top + height };
  },

  // Zooms by `factor` keeping the point (px, py) of the viewport still;
  // the viewport's centre when none is given.
  zoom(factor, px, py) {
    const rect = this.viewRect();
    const cx = px ?? rect.width / 2;
    const cy = py ?? rect.height / 2;
    const scale = Math.min(MAX_SCALE, Math.max(MIN_SCALE, this.scale * factor));
    const ratio = scale / this.scale;
    this.x = cx - (cx - this.x) * ratio;
    this.y = cy - (cy - this.y) * ratio;
    this.scale = scale;
    this.moved = true;
    this.apply();
  },

  // Scales the whole flow into the viewport and centres it: a flow that
  // has room is zoomed in, up to FIT_MAX_SCALE with a margin around it.
  // The world's own size is read untransformed.
  fit() {
    const world = this.world();
    if (!world) return;
    const rect = this.viewRect();
    const width = world.offsetWidth;
    const height = world.offsetHeight;
    if (!width || !height) return;
    const room = Math.min(rect.width / width, rect.height / height);
    this.scale =
      room > 1 ? Math.min(FIT_MAX_SCALE, Math.max(1, room * FIT_MARGIN)) : Math.max(MIN_SCALE, room);
    this.x = Math.max(0, (rect.width - width * this.scale) / 2);
    this.y = Math.max(0, (rect.height - height * this.scale) / 2);
    this.moved = false;
    this.apply();
  },

  // A patch can replace the viewport and the world, so they are looked up
  // again after each one.
  observeSizes() {
    const world = this.world();
    if (this.observed && this.observed.viewport === this.viewport && this.observed.world === world) return;
    this.sized.disconnect();
    this.observed = { viewport: this.viewport, world };
    // The flow's own width decides the details' room; details over the canvas
    // leave the canvas's size alone.
    this.sized.observe(this.el);
    if (this.viewport) this.sized.observe(this.viewport);
    if (world) this.sized.observe(world);
  },

  // With a step picked its panel takes the viewport's room: scaling the flow
  // under the user at every pick would lose their place, so it only pans.
  // Closing the panel fits again.
  sizeChanged() {
    this.applySummaryFold();
    this.applyDetails();
    this.drawPairLines();
    if (this.selected) this.reveal();
    else if (!this.moved) this.fit();
    // The widest a panel may be follows the canvas's size.
    this.syncResizeValues();
  },

  // Pans just far enough to show the selected node, which does not count as
  // the user moving the view: a flow left as fitted goes on fitting.
  reveal() {
    const node = this.selected && this.el.querySelector(`[data-flow-node="${CSS.escape(this.selected)}"]`);
    if (!node || !this.viewport) return;
    const view = this.viewRect();
    const box = node.getBoundingClientRect();
    if (!view.width || !view.height) return;
    this.x += panBy(box.left, box.right, view.left, visibleRight(view, box, this.detailsOver()));
    this.y += panBy(box.top, box.bottom, view.top, view.bottom);
    this.apply();
  },

  reset() {
    this.scale = 1;
    this.x = 0;
    this.y = 0;
    this.moved = true;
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
    const text = document.fullscreenElement === this.el ? "Exit fullscreen" : "Fullscreen";
    this.controlEls("[data-flow-fullscreen-label]").forEach((label) => (label.textContent = text));
    // The viewport changed size; fit once it has been laid out.
    requestAnimationFrame(() => this.fit());
  },

  // The elements matching `selector` in the hook element and in the
  // controls drawn outside it for this canvas.
  controlEls(selector) {
    const named = document.querySelectorAll(`[data-flow-controls-for="${CSS.escape(this.el.id)}"] ${selector}`);
    return new Set([...this.el.querySelectorAll(selector), ...named]);
  },

  action(name) {
    switch (name) {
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
  },

  // A click on one of the canvas's controls, wherever it is drawn; whether
  // it was on one.
  control(e) {
    const action = e.target.closest("[data-flow-action]");
    if (action) {
      this.action(action.dataset.flowAction);
      return true;
    }

    const orientation = e.target.closest("[data-flow-orientation]");
    if (orientation) {
      this.orientation = orientation.dataset.flowOrientation;
      writeOrientation(this.orientation);
      // From Parallel or Text, back to the canvas (the server draws it again).
      if (editorLayout(this.el.dataset.layout)) {
        this.pushEventTo(this.el, "flow_layout", { layout: "canvas" });
      }
      this.applyOrientation();
      requestAnimationFrame(() => this.fit());
      return true;
    }

    // Parallel and Text are the server's to draw. Fullscreen shows the canvas
    // alone, without their Save or the way back: it ends.
    if (e.target.closest("[data-flow-layout]")) {
      if (document.fullscreenElement === this.el) this.toggleFullscreen();
      return true;
    }
    return false;
  },

  click(e) {
    if (this.control(e)) return;

    if (e.target.closest("[data-flow-toolbar]")) {
      if (e.target.closest("[data-flow-toolbar-grip]") && !this.gripMoved) this.moveToolbar(nextCorner(this.corner));
      return;
    }

    // A link in a node (a Call step's callee) opens what it names, and
    // does not pick the node, nor does a Call step's open/close toggle, a
    // long list's Show more (`ClampBox`) or a step's Play button; a click in a step's live result is its own.
    if (
      e.target.closest("a[href]") ||
      e.target.closest("[data-flow-call-toggle]") ||
      e.target.closest("[data-flow-clamp-toggle]") ||
      e.target.closest("[data-flow-play]") ||
      e.target.closest("[data-flow-result]")
    )
      return;

    const node = e.target.closest("[data-flow-node]");
    if (node && !this.dragged) {
      this.selected = node.dataset.flowNode;
      this.markSelected();
      this.pushEventTo(this.el, "select_node", { path: this.selected });
      if (this.selected === this.el.dataset.flowSelected) this.foldDetails(false);
      // Picked with the panel already open, the viewport keeps its size.
      this.reveal();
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
    // A step's Play button is clicked, never a handle to pan or move.
    if (e.target.closest("[data-flow-play]")) return;
    // The step's live result (`data-flow-result`) is resized and scrolled
    // as it is: no pan, no move starts there; its size when let go is kept.
    if (e.target.closest("[data-flow-result]")) {
      window.addEventListener("pointerup", this.onResultResized);
      return;
    }
    const branch = this.el.dataset.editing === "true" && e.target.closest("[data-flow-branch-handle]");
    if (branch) {
      const lane = branch.closest("[data-flow-branch-of]");
      this.move = {
        kind: "branch",
        path: lane.dataset.flowBranchOf,
        from: parseInt(lane.dataset.branch, 10),
        node: lane,
        x: e.clientX,
        y: e.clientY,
        started: false,
      };
      this.dragged = false;
      window.addEventListener("pointermove", this.onPointerMove);
      window.addEventListener("pointerup", this.onPointerUp);
      e.preventDefault();
      return;
    }
    const handle = this.el.dataset.editing === "true" && e.target.closest("[data-flow-draggable]");
    if (handle) {
      this.move = { path: handle.dataset.flowNode, node: handle, x: e.clientX, y: e.clientY, started: false };
      this.dragged = false;
      window.addEventListener("pointermove", this.onPointerMove);
      window.addEventListener("pointerup", this.onPointerUp);
      return;
    }
    this.drag = { x: e.clientX, y: e.clientY, ox: this.x, oy: this.y };
    this.dragged = false;
    window.addEventListener("pointermove", this.onPointerMove);
    window.addEventListener("pointerup", this.onPointerUp);
  },

  pointerMove(e) {
    if (this.move) return this.moveNode(e);
    if (!this.drag) return;
    const dx = e.clientX - this.drag.x;
    const dy = e.clientY - this.drag.y;
    if (!this.dragged && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
    this.dragged = true;
    this.viewport.setAttribute("data-dragging", "");
    this.x = this.drag.ox + dx;
    this.y = this.drag.oy + dy;
    this.moved = true;
    this.apply();
  },

  pointerUp(e) {
    if (this.move) {
      const started = this.move.started;
      this.endMove(started && e);
      window.removeEventListener("pointermove", this.onPointerMove);
      window.removeEventListener("pointerup", this.onPointerUp);
      if (started) {
        this.dragged = true;
        setTimeout(() => (this.dragged = false), 0);
      }
      return;
    }
    this.drag = null;
    this.viewport.removeAttribute("data-dragging");
    window.removeEventListener("pointermove", this.onPointerMove);
    window.removeEventListener("pointerup", this.onPointerUp);
    // The click that ends a drag comes after pointerup; let it see `dragged`.
    setTimeout(() => (this.dragged = false), 0);
  },

  moveNode(e) {
    const move = this.move;
    if (!move.started) {
      if (Math.hypot(e.clientX - move.x, e.clientY - move.y) < DRAG_THRESHOLD) return;
      move.started = true;
      move.ghost = document.createElement("div");
      move.ghost.className = "alternera-flow-ghost";
      const name = move.node.querySelector(move.kind === "branch" ? ".alternera-flow-lane-label" : ".alternera-flow-node-name");
      move.ghost.textContent = name ? name.textContent : move.path;
      document.body.appendChild(move.ghost);
      // The node's own box (a step's, with its Play button; a container's
      // head stands for the container); a branch is its lane.
      move.box =
        move.kind === "branch"
          ? move.node
          : move.node.closest(".alternera-flow-node-box") ||
            (move.node.classList.contains("alternera-flow-container-head") &&
              move.node.closest(".alternera-flow-container")) ||
            move.node;
      move.box.setAttribute("data-flow-moving", "");
      this.el.setAttribute("data-moving", "");
      window.addEventListener("keydown", this.onMoveKey, true);
    }
    move.ghost.style.left = `${e.clientX + 12}px`;
    move.ghost.style.top = `${e.clientY + 12}px`;
    const under = document.elementFromPoint(e.clientX, e.clientY);
    const target = move.kind === "branch" ? this.branchUnder(under, move) : this.slotUnder(under, move);
    if (target !== move.slot) {
      if (move.slot) move.slot.removeAttribute("data-drop-hover");
      if (target) target.setAttribute("data-drop-hover", "");
      move.slot = target;
    }
  },

  slotUnder(under, move) {
    const slot = under && under.closest("[data-flow-slot]");
    return slot && this.el.contains(slot) && !move.box.contains(slot) ? slot : null;
  },

  // Another branch of the same choice: the nearest lane up from the
  // pointer that is one (a lane nested in a branch is not).
  branchUnder(under, move) {
    let lane = under && under.closest("[data-flow-branch-of]");
    while (lane && lane.dataset.flowBranchOf !== move.path) {
      lane = lane.parentElement && lane.parentElement.closest("[data-flow-branch-of]");
    }
    return lane && lane !== move.node ? lane : null;
  },

  // Puts the dragged node down: on the place under the pointer when
  // `drop` is the pointerup event and there is one, else where it was.
  endMove(drop) {
    const move = this.move;
    if (!move) return;
    this.move = null;
    window.removeEventListener("keydown", this.onMoveKey, true);
    if (move.ghost) move.ghost.remove();
    if (move.box) move.box.removeAttribute("data-flow-moving");
    if (move.slot) move.slot.removeAttribute("data-drop-hover");
    this.el.removeAttribute("data-moving");
    if (drop && move.slot && move.kind === "branch") {
      this.pushEventTo(this.el, "flow_move_branch", {
        path: move.path,
        from: move.from,
        to: parseInt(move.slot.dataset.branch, 10),
      });
    } else if (drop && move.slot) {
      this.pushEventTo(this.el, "flow_move", {
        path: move.path,
        list: move.slot.dataset.list,
        index: parseInt(move.slot.dataset.index, 10),
      });
    }
  },

  wheel(e) {
    if (!(e.ctrlKey || e.metaKey)) return;
    e.preventDefault();
    const rect = this.viewRect();
    const factor = Math.exp(-e.deltaY * 0.0025);
    this.zoom(factor, e.clientX - rect.left, e.clientY - rect.top);
  },

  key(e) {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    // The step's live result scrolls with the arrow keys once focused, as
    // it is skipped by click() and pointerDown(): the canvas does not pan.
    if (e.target.closest("[data-flow-result]")) return;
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
        this.moved = true;
        this.apply();
        break;
      case "ArrowRight":
        this.x -= pan;
        this.moved = true;
        this.apply();
        break;
      case "ArrowUp":
        this.y += pan;
        this.moved = true;
        this.apply();
        break;
      case "ArrowDown":
        this.y -= pan;
        this.moved = true;
        this.apply();
        break;
      default:
        return;
    }
    e.preventDefault();
  },
};
