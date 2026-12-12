// EditingFocus: tells the pipeline editor's editing session where this
// participant is (PipelinesLive.Editor, on #pipeline-editor-form), and draws
// where the others are: their mouse pointers and text carets.
//
// A field carries data-editing-node (the node's id in the document, "meta"
// for the pipeline's own fields, "labels" for a label value) and
// data-editing-field; a step's plugin settings are one field, on the
// fieldset around the plugin's editor. A node card carries
// data-editing-node alone.
//
// Where this participant is lasts until it goes elsewhere: a pointerdown or a
// focusin inside a [data-editing-node] pushes "editing_focus" {node, field}
// (field null outside a field), so a click anywhere in a step puts this
// participant in that step. A field that loses the focus to nothing within
// BLUR_MS leaves this participant in its node ({node, field: null}), not
// nowhere. "editing_blur" goes only when a click or focus lands inside the
// form outside any [data-editing-node]. The same place is never pushed
// twice in a row. Nothing is held: the others' fields stay enabled.
//
// Pointers and carets ("editing_cursor" {kind, position}, at most one per
// CURSOR_MS per kind, the last one always sent):
//   pointer  {node, field, rx, ry}: the mouse as fractions of the box of
//            the field under it, or else of its node, so it lands on the
//            same spot of the same step on a screen of another size; null
//            when it leaves the form or is over no node.
//   caret    {node, field, input, offset}: the character offset in a text
//            input or textarea of a field; `input` is its index among the
//            field's text inputs (a step's settings field holds several);
//            null when it loses the focus. The Lua code editor (the
//            LuaEditor hook) reports its caret as the DOM event
//            "editing:caret" {offset} on its textarea.
// Another participant's value: LiveView never patches the value of a focused
// input, so a field this participant had focused would keep the old text, and
// the form, which posts every field, would carry it. The editor pushes
// "editing:field-value" {values: [{node, field, input, from, to}]} (or
// {id, from, to}, a condition's input by its DOM id) for what another
// participant changed; the control (`input` among the field's
// value controls: every input but checkboxes, radios, hidden ones and
// buttons, and textareas and selects) takes `to` when it still holds
// `from`, that is when its user has not typed there since.
//
// What another participant changed arrives as "editing:flash" {targets: [{node,
// field}], name, color}: each target rings for a moment and is labelled
// "<name> changed this" (AlterneraWeb.EditingFeedback).
//
// The others' arrive as the push event "editing:cursor" {participant_id, name,
// kind, position, color} (color: a background class of the participant's) and
// are drawn into the form's [data-editing-cursors] (phx-update="ignore",
// over the form, pointer-events none), positioned from the target
// element's box, again on every scroll, resize, layout change and patch.
// A caret is placed at its offset with a mirror element copying the
// field's text layout; a caret in the Lua editor goes to that editor as
// the DOM event
// "editing:remote-carets" [{participant_id, name, color, offset}] on its
// textarea, which CodeMirror draws itself. "editing:participants" {ids} drops
// the cursors of participants that left; a pointer without news for
// POINTER_STALE_MS goes too. A target not found or not visible (a
// collapsed step) hides the cursor until it shows again.

const BLUR_MS = 150;
const ACTIVE_MS = 8000;
const JOIN_PULSE_MS = 3600;
const AGENT_PULSE_MS = 15000;

// What a change's glow goes on: the field's own visible controls (an
// input, a textarea, a header row's name and value), so a field in a
// stretched grid cell does not glow down to the cell's bottom; a place
// with more (a step's settings) glows whole.
function glowParts(el) {
  const controls = valueControls(el).filter((c) => !luaTextarea(c) && visible(c));
  return controls.length >= 1 && controls.length <= 2 ? controls : [el];
}

// The controls of `keys` in a step's settings: a plugin editor names its
// controls "<card>-<setting>" (a script's code editor "<card>-source-cm"),
// the setting's underscores as dashes. The whole settings when none shows.
function settingParts(el, keys) {
  const found = [];
  for (const key of keys) {
    for (const name of new Set([key, key.replace(/_/g, "-")])) {
      const esc = CSS.escape(name);
      const control = el.querySelector(`[id$="-${esc}-cm"]`) || el.querySelector(`[id$="-${esc}"]`);
      if (control && visible(control)) {
        found.push(control);
        break;
      }
    }
  }
  return found.length > 0 ? found : [el];
}

// The colour a background class paints (a participant's colour class), as CSS.
export function colourOf(colorClass) {
  if (!colorClass) return "rgb(99 102 241)";
  const probe = document.createElement("span");
  probe.className = colorClass;
  probe.style.display = "none";
  document.body.appendChild(probe);
  const colour = getComputedStyle(probe).backgroundColor;
  probe.remove();
  return colour && colour !== "rgba(0, 0, 0, 0)" ? colour : "rgb(99 102 241)";
}
const CURSOR_MS = 100;
const POINTER_STALE_MS = 10000;

const TEXT_TYPES = new Set(["", "text", "search", "url", "tel", "password"]);

function target(el) {
  if (!(el instanceof Element)) return null;
  const field = el.closest("[data-editing-field]");
  const node = (field && field.dataset.editingNode) || el.closest("[data-editing-node]")?.dataset.editingNode;
  if (!node) return null;
  return { node, field: field ? field.dataset.editingField : null };
}

function same(a, b) {
  if (!a || !b) return a === b;
  return a.node === b.node && a.field === b.field;
}

function textControl(el) {
  if (el instanceof HTMLTextAreaElement) return true;
  return el instanceof HTMLInputElement && TEXT_TYPES.has((el.getAttribute("type") || "").toLowerCase());
}

// The field's text inputs, in document order: the field itself when it is
// one, else the ones inside it.
function textControls(fieldEl) {
  if (textControl(fieldEl)) return [fieldEl];
  return Array.from(fieldEl.querySelectorAll("input, textarea")).filter(textControl);
}

const NOT_VALUE_TYPES = new Set(["checkbox", "radio", "hidden", "button", "submit", "reset", "file", "image"]);

// The field's controls that hold a typed value, in document order.
function valueControls(fieldEl) {
  const own = (el) =>
    el instanceof HTMLTextAreaElement ||
    el instanceof HTMLSelectElement ||
    (el instanceof HTMLInputElement && !NOT_VALUE_TYPES.has((el.getAttribute("type") || "").toLowerCase()));
  if (own(fieldEl)) return [fieldEl];
  return Array.from(fieldEl.querySelectorAll("input, textarea, select")).filter(own);
}

// Line endings as a textarea gives them back.
function sameText(a, b) {
  return String(a ?? "").replace(/\r\n/g, "\n") === String(b ?? "").replace(/\r\n/g, "\n");
}



// The agent-change marks this browser's user has seen ("editing_mark_seen"),
// kept across visits; a per-viewer convenience, so lost storage only shows
// a mark again.
const SEEN_MARKS_KEY = "alternera-editing-seen-marks";

export function loadSeenMarks() {
  try {
    return new Set(JSON.parse(window.localStorage.getItem(SEEN_MARKS_KEY) || "[]"));
  } catch (_e) {
    return new Set();
  }
}

export function saveSeenMarks(keys) {
  try {
    const seen = Array.from(loadSeenMarks());
    const all = Array.from(new Set(seen.concat(keys))).slice(-500);
    window.localStorage.setItem(SEEN_MARKS_KEY, JSON.stringify(all));
  } catch (_e) {
    // Storage refused (a private window): the mark is seen for this page only.
  }
}


function luaTextarea(el) {
  return el instanceof HTMLTextAreaElement && el.getAttribute("phx-hook") === "LuaEditor";
}

// The element a remote position names: the field, or the node card.
function findTarget(root, { node, field }) {
  const n = CSS.escape(node);
  const selector = field
    ? `[data-editing-node="${n}"][data-editing-field="${CSS.escape(field)}"]`
    : `[data-editing-node="${n}"]:not([data-editing-field])`;
  return root.querySelector(selector);
}

function visible(el) {
  if (!el || !el.isConnected || el.getClientRects().length === 0) return false;
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}

// A callback run at most once per `ms`, the last call always run.
function throttle(ms, fn) {
  let last = 0;
  let timer = null;
  let pending = null;

  const run = () => {
    timer = null;
    last = Date.now();
    const args = pending;
    pending = null;
    fn(...args);
  };

  const call = (...args) => {
    pending = args;
    if (timer) return;
    const wait = ms - (Date.now() - last);
    if (wait <= 0) run();
    else timer = setTimeout(run, wait);
  };

  call.now = (...args) => {
    clearTimeout(timer);
    pending = args;
    run();
  };

  call.cancel = () => {
    clearTimeout(timer);
    timer = null;
    pending = null;
  };

  return call;
}

const MIRROR_PROPS = [
  "boxSizing",
  "width",
  "borderTopWidth",
  "borderRightWidth",
  "borderBottomWidth",
  "borderLeftWidth",
  "borderStyle",
  "paddingTop",
  "paddingRight",
  "paddingBottom",
  "paddingLeft",
  "fontStyle",
  "fontVariant",
  "fontWeight",
  "fontStretch",
  "fontSize",
  "fontSizeAdjust",
  "lineHeight",
  "fontFamily",
  "textAlign",
  "textTransform",
  "textIndent",
  "letterSpacing",
  "wordSpacing",
  "tabSize",
];

function lineHeight(style) {
  const value = parseFloat(style.lineHeight);
  return Number.isNaN(value) ? parseFloat(style.fontSize) * 1.2 : value;
}

// Where character `offset` of `control` (an input or textarea) is drawn,
// relative to the control's border box and after its scroll: {left, top,
// height}, or null when it is scrolled out of the control's view.
function caretInControl(control, offset) {
  const style = getComputedStyle(control);
  const textarea = control instanceof HTMLTextAreaElement;
  const mirror = document.createElement("div");

  for (const prop of MIRROR_PROPS) mirror.style[prop] = style[prop];
  Object.assign(mirror.style, {
    position: "absolute",
    visibility: "hidden",
    top: "0",
    left: "-9999px",
    overflow: "hidden",
    whiteSpace: textarea ? "pre-wrap" : "pre",
    overflowWrap: textarea ? "break-word" : "normal",
  });
  if (textarea && control.scrollHeight > control.clientHeight) mirror.style.overflowY = "scroll";

  const value = control.value || "";
  const at = Math.min(offset, value.length);
  mirror.textContent = value.slice(0, at);
  const marker = document.createElement("span");
  marker.textContent = value.slice(at) || ".";
  mirror.appendChild(marker);
  document.body.appendChild(mirror);

  // The marker's offsets are from the mirror's padding box; the control's
  // border box starts a border earlier.
  const borderTop = parseFloat(style.borderTopWidth) || 0;
  const borderLeft = parseFloat(style.borderLeftWidth) || 0;
  const height = lineHeight(style);
  const left = borderLeft + marker.offsetLeft - control.scrollLeft;
  let top = borderTop + marker.offsetTop - control.scrollTop;
  mirror.remove();

  // An input centres its one line in its content box.
  if (!textarea) {
    const padTop = parseFloat(style.paddingTop) || 0;
    const padBottom = parseFloat(style.paddingBottom) || 0;
    top = borderTop + padTop + (control.clientHeight - padTop - padBottom - height) / 2;
  }

  // Clipped to the control's view.
  if (left < borderLeft - 1 || left > borderLeft + control.clientWidth + 1) return null;
  if (top < borderTop - 1 || top + height / 2 > borderTop + control.clientHeight) return null;

  return { left, top, height };
}

function makeLabel(name, color) {
  const label = document.createElement("span");
  label.className = `${color} text-white shadow-sm`;
  label.textContent = name;
  Object.assign(label.style, {
    position: "absolute",
    whiteSpace: "nowrap",
    fontSize: "10px",
    lineHeight: "14px",
    fontWeight: "600",
    padding: "0 4px",
    borderRadius: "3px",
  });
  return label;
}

function makePointer(id, name, color) {
  const el = document.createElement("div");
  el.id = `editing-pointer-${id}`;
  el.dataset.editingCursor = "pointer";
  Object.assign(el.style, { position: "absolute", top: "0", left: "0", display: "none" });

  const svgNS = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(svgNS, "svg");
  svg.setAttribute("width", "16");
  svg.setAttribute("height", "18");
  svg.setAttribute("viewBox", "0 0 16 18");
  svg.style.display = "block";
  const path = document.createElementNS(svgNS, "path");
  path.setAttribute("d", "M1 1 L1 15 L5 11.2 L7.8 17 L10.3 15.9 L7.6 10.3 L13 10.3 Z");
  path.setAttribute("fill", "currentColor");
  path.setAttribute("stroke", "white");
  path.setAttribute("stroke-width", "1.2");
  path.setAttribute("stroke-linejoin", "round");
  svg.appendChild(path);

  const label = makeLabel(name, color);
  Object.assign(label.style, { left: "12px", top: "16px" });

  el.append(svg, label);
  return el;
}

function makeCaret(id, name, color) {
  const el = document.createElement("div");
  el.id = `editing-caret-${id}`;
  el.dataset.editingCursor = "caret";
  Object.assign(el.style, { position: "absolute", top: "0", left: "0", width: "2px", display: "none" });

  const bar = document.createElement("div");
  bar.className = color;
  Object.assign(bar.style, { width: "2px", height: "100%" });

  const label = makeLabel(name, color);
  Object.assign(label.style, { left: "0", bottom: "100%", borderBottomLeftRadius: "0" });

  el.append(bar, label);
  return el;
}

function safeId(id) {
  return String(id).replace(/[^A-Za-z0-9_-]/g, "_");
}

const EditingFocus = {
  mounted() {
    // What was pushed last: {node, field}, or null for nowhere.
    this.current = null;
    this.blurTimer = null;

    this.moveTo = (where) => {
      if (same(where, this.current)) return;
      this.current = where;
      if (where) this.pushEventTo(this.el, "editing_focus", where);
      else this.pushEventTo(this.el, "editing_blur", {});
    };

    this.onEnter = (event) => {
      clearTimeout(this.blurTimer);
      this.blurTimer = null;
      this.moveTo(target(event.target));
    };

    // A field lost the focus: unless something else takes it soon, stay
    // in the field's node.
    this.onFocusOut = (event) => {
      clearTimeout(this.blurTimer);
      this.blurTimer = setTimeout(() => {
        this.blurTimer = null;
        if (this.current && this.current.field) this.moveTo({ node: this.current.node, field: null });
      }, BLUR_MS);
      this.caretOut(event);
    };

    this.el.addEventListener("pointerdown", this.onEnter);
    this.el.addEventListener("focusin", this.onEnter);
    this.el.addEventListener("focusout", this.onFocusOut);

    this.mountSending();
    this.mountDrawing();
  },

  updated() {
    this.scheduleLayout();
  },

  destroyed() {
    clearTimeout(this.blurTimer);
    this.el.removeEventListener("pointerdown", this.onEnter);
    this.el.removeEventListener("focusin", this.onEnter);
    this.el.removeEventListener("focusout", this.onFocusOut);
    this.unmountSending();
    this.unmountDrawing();
  },

  // ── this participant's pointer and caret ─────────────────────────────────────

  mountSending() {
    // The last position pushed per kind, as JSON, so a repeat is not sent.
    this.sent = { pointer: "null", caret: "null" };

    const push = (kind, position) => {
      const json = JSON.stringify(position);
      if (this.sent[kind] === json) return;
      this.sent[kind] = json;
      this.pushEventTo(this.el, "editing_cursor", { kind, position });
    };

    this.pushPointer = throttle(CURSOR_MS, (position) => push("pointer", position));
    this.pushCaret = throttle(CURSOR_MS, (position) => push("caret", position));

    this.onPointerMove = (event) => {
      if (event.pointerType === "touch") return;
      this.pushPointer(this.pointerPosition(event));
    };

    this.onPointerLeave = () => this.pushPointer.now(null);

    this.onCaret = (event) => {
      const el = event.target;
      if (!textControl(el) || el !== document.activeElement) return;
      const where = this.caretPlace(el);
      if (!where) return;
      const offset = el.selectionStart;
      if (typeof offset !== "number") return;
      this.pushCaret({ ...where, offset });
    };

    // The Lua editor's caret, from its hook: {offset} or {offset: null}.
    this.onLuaCaret = (event) => {
      const offset = event.detail && event.detail.offset;
      const where = this.caretPlace(event.target);
      if (Number.isInteger(offset) && offset >= 0 && where) this.pushCaret({ ...where, offset });
      else this.pushCaret.now(null);
    };

    this.caretEvents = ["focusin", "input", "keyup", "click", "select"];
    this.el.addEventListener("pointermove", this.onPointerMove);
    this.el.addEventListener("pointerleave", this.onPointerLeave);
    for (const name of this.caretEvents) this.el.addEventListener(name, this.onCaret);
    this.el.addEventListener("editing:caret", this.onLuaCaret);
  },

  unmountSending() {
    this.pushPointer.cancel();
    this.pushCaret.cancel();
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerleave", this.onPointerLeave);
    for (const name of this.caretEvents) this.el.removeEventListener(name, this.onCaret);
    this.el.removeEventListener("editing:caret", this.onLuaCaret);
  },

  // A text input lost the focus: no caret, unless another text input of
  // the form has it right after.
  caretOut(event) {
    if (!textControl(event.target)) return;
    setTimeout(() => {
      const active = document.activeElement;
      if (!(active && this.el.contains(active) && textControl(active))) this.pushCaret.now(null);
    }, 0);
  },

  pointerPosition(event) {
    if (!(event.target instanceof Element)) return null;
    const el =
      event.target.closest("[data-editing-field]") || event.target.closest("[data-editing-node]:not([data-editing-field])");
    if (!el || !this.el.contains(el)) return null;
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return null;
    const unit = (v) => Math.round(Math.min(1, Math.max(0, v)) * 10000) / 10000;
    return {
      node: el.dataset.editingNode,
      field: el.dataset.editingField || null,
      rx: unit((event.clientX - rect.left) / rect.width),
      ry: unit((event.clientY - rect.top) / rect.height),
    };
  },

  // {node, field, input} of a text input in a field, or null.
  caretPlace(control) {
    const fieldEl = control.closest("[data-editing-field]");
    if (!fieldEl || !fieldEl.dataset.editingNode || !this.el.contains(fieldEl)) return null;
    const input = textControls(fieldEl).indexOf(control);
    if (input < 0) return null;
    return { node: fieldEl.dataset.editingNode, field: fieldEl.dataset.editingField || null, input };
  },

  // ── the others' pointers and carets ─────────────────────────────────────

  mountDrawing() {
    // participant_id → {name, color, pointer, caret, pointerAt, pointerEl, caretEl}
    this.remote = new Map();
    // Lua textareas sent carets last, → the JSON sent.
    this.luaSent = new Map();
    this.layoutFrame = null;

    // Every hook of the LiveView hears every event it pushes, and two
    // editors can be on one page (the Workbench's panes): an event names
    // the form it is for (`scope`), and this hook takes only its own.
    this.handleEvent("editing:cursor", (info) => this.mine(info) && this.onRemoteCursor(info));
    this.handleEvent(
      "editing:field-value",
      (info) => this.mine(info) && this.onRemoteValues(info.values || [])
    );
    this.handleEvent("editing:flash", (info) => this.mine(info) && this.onFlash(info));
    // What an agent changed is marked by the page itself
    // (EditingPresence's pills); this browser remembers which marks its
    // user has seen, across visits: their Seen buttons carry the keys, and
    // the ones seen before are told to the editor once it is here.
    this.onMarkSeen = (event) => {
      const button = event.target.closest && event.target.closest("[data-mark-seen]");
      if (button) saveSeenMarks(button.dataset.markSeen.split("|"));
    };
    this.el.addEventListener("click", this.onMarkSeen);
    const seenBefore = Array.from(loadSeenMarks());
    if (seenBefore.length > 0) this.pushEventTo(this.el, "editing_mark_seen", { keys: seenBefore });
    // Who is active and who just came, on the heading's chips: a participant's
    // dot pings for ACTIVE_MS after its pointer, caret, typing or a change
    // of its; a participant that joins makes its chip pulse a few times. The
    // classes go on through this.js(), so the page's patches keep them.
    this.activeTimers = new Map();
    this.knownParticipants = new Set(
      Array.from(this.presence()?.querySelectorAll("[data-editing-participant]") || []).map(
        (el) => el.dataset.editingParticipant
      )
    );

    this.handleEvent("editing:participants", (info) => {
      if (!this.mine(info)) return;
      const { ids, typing } = info;
      const keep = new Set(ids || []);
      for (const id of Array.from(this.remote.keys())) if (!keep.has(id)) this.dropParticipant(id);
      for (const id of keep) if (!this.knownParticipants.has(id)) this.pulseJoin(id);
      this.knownParticipants = keep;
      for (const id of typing || []) this.markActive(id);
      this.scheduleLayout();
    });

    this.onLayoutChange = () => this.scheduleLayout();
    // Capture: the modal body, the form's column and every textarea scroll
    // on their own.
    document.addEventListener("scroll", this.onLayoutChange, true);
    window.addEventListener("resize", this.onLayoutChange);
    this.el.addEventListener("input", this.onLayoutChange);

    this.resizeObserver = new ResizeObserver(this.onLayoutChange);
    this.resizeObserver.observe(this.el);

    // A step folded or unfolded where another grows as much changes no
    // size of the form: watch the markup too, but not the overlay's own nor
    // CodeMirror's (its size changes reach the ResizeObserver).
    this.mutationObserver = new MutationObserver((records) => {
      const overlay = this.overlay();
      const outside = (r) => {
        const el = r.target instanceof Element ? r.target : r.target.parentElement;
        return el && !(overlay && overlay.contains(el)) && !el.closest(".cm-editor");
      };
      if (records.some(outside)) this.scheduleLayout();
    });
    this.mutationObserver.observe(this.el, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["class", "hidden", "open", "style"],
    });

    this.staleTimer = setInterval(() => {
      const now = Date.now();
      let changed = false;
      for (const participant of this.remote.values()) {
        if (participant.pointer && now - participant.pointerAt > POINTER_STALE_MS) {
          participant.pointer = null;
          changed = true;
        }
      }
      if (changed) this.scheduleLayout();
    }, 1000);
  },

  unmountDrawing() {
    this.el.removeEventListener("click", this.onMarkSeen);
    for (const timer of this.activeTimers.values()) clearTimeout(timer);
    if (this.layoutFrame) cancelAnimationFrame(this.layoutFrame);
    clearInterval(this.staleTimer);
    document.removeEventListener("scroll", this.onLayoutChange, true);
    window.removeEventListener("resize", this.onLayoutChange);
    this.el.removeEventListener("input", this.onLayoutChange);
    this.resizeObserver.disconnect();
    this.mutationObserver.disconnect();
  },

  overlay() {
    return this.el.querySelector("[data-editing-cursors]");
  },

  // Whether a pushed event is this editor's: it names this form (`scope`),
  // or no form at all.
  mine(payload) {
    return !payload || !payload.scope || payload.scope === this.el.id;
  },

  // The heading's chips of this editor's session: the element the form
  // names (`data-presence-id`, the test editor's "test-editing-presence"),
  // else "editing-presence" (the pipeline editor's). Two editors can be on
  // one page (the Workbench's panes), each with its own heading.
  presence() {
    return this.el.ownerDocument.getElementById(this.el.dataset.presenceId || "editing-presence");
  },

  // Another participant's values, into the controls whose user has not typed
  // there since (see the header).
  // What another participant just changed: each target (a field, else its
  // node) rings for a moment (the "editing-flash" animation) and carries a
  // label with who changed it, in their colour, over the page.
  onFlash({ targets, participant_id, name, color, label: withLabel = true }) {
    this.markActive(participant_id);
    const overlay = this.overlay();
    for (const { node, field, keys } of targets || []) {
      const el = (field && findTarget(this.el, { node, field })) || findTarget(this.el, { node, field: null }) ||
        this.el.querySelector(`[data-editing-node="${CSS.escape(node || "")}"]`);
      if (!el || !visible(el)) continue;
      // A step's settings: the controls of the settings that changed (a
      // script's code editor), else the whole settings.
      const parts = keys ? settingParts(el, keys) : glowParts(el);

      // An agent's change (no label: its pill says who) pulses gently in
      // the agent's colour for as long as its pill does; a person's rings
      // once.
      if (!withLabel) {
        for (const part of parts) this.pulseAgentChange(part, color);
        continue;
      }

      for (const part of parts) {
        part.classList.remove("editing-flash");
        void part.offsetWidth;
        part.classList.add("editing-flash");
        setTimeout(() => part.classList.remove("editing-flash"), 2600);
      }

      if (overlay && name && withLabel) {
        const label = makeLabel(`${name} changed this`, color || "bg-amber-500");
        label.dataset.editingFlash = "true";
        const box = overlay.getBoundingClientRect();
        const rect = el.getBoundingClientRect();
        // As the marks' badges: inside a tall place, below its heading line;
        // over a small field's top-right corner.
        const tall = rect.height > 80;
        label.style.position = "absolute";
        label.style.left = `${Math.max(0, rect.right - box.left - (tall ? 6 : 4))}px`;
        label.style.top = `${Math.max(0, (tall ? rect.top + 30 : rect.top - 2) - box.top)}px`;
        label.style.transform = tall ? "translate(-100%, 0)" : "translate(-100%, -100%)";
        overlay.appendChild(label);
        setTimeout(() => label.remove(), 3000);
      }
    }
  },

  onRemoteValues(values) {
    for (const { id, node, field, input, from, to } of values) {
      let control = null;
      if (id) {
        control = document.getElementById(id);
        if (control && !this.el.contains(control)) control = null;
      } else {
        const fieldEl = findTarget(this.el, { node, field });
        control = fieldEl && valueControls(fieldEl)[input || 0];
      }
      if (!control || luaTextarea(control)) continue;
      if (sameText(control.value, from) && !sameText(control.value, to)) control.value = to;
    }
  },

  presenceChip(id) {
    const presence = this.presence();
    return presence && presence.querySelector(`[data-editing-participant="${CSS.escape(id)}"]`);
  },

  // The participant's dot in the heading pings until it has been still for
  // ACTIVE_MS.
  markActive(id) {
    const chip = id && this.presenceChip(id);
    const ping = chip && chip.querySelector("[data-editing-ping]");
    if (!ping) return;
    if (!this.activeTimers.has(id)) {
      this.js().removeClass(ping, "hidden");
      this.js().addClass(ping, "animate-ping");
    }
    clearTimeout(this.activeTimers.get(id));
    this.activeTimers.set(
      id,
      setTimeout(() => {
        this.activeTimers.delete(id);
        const current = this.presenceChip(id)?.querySelector("[data-editing-ping]");
        if (!current) return;
        this.js().removeClass(current, "animate-ping");
        this.js().addClass(current, "hidden");
      }, ACTIVE_MS)
    );
  },

  // The place an agent changed: a soft glow in the agent's colour, pulsing
  // for AGENT_PULSE_MS. The colour is the one its colour class paints,
  // read off a probe; the class goes on through this.js() so patches keep
  // it.
  pulseAgentChange(el, colorClass) {
    // The colour as an attribute set through this.js(): a patch would drop
    // an inline style set directly. The places marked this way carry no
    // style of their own.
    this.js().setAttribute(el, "style", `--editing-pulse-color: ${colourOf(colorClass)}`);
    // Already pulsing (a second change soon after): it goes on longer.
    if (!el._agentPulseTimer) this.js().addClass(el, "editing-agent-pulse");
    clearTimeout(el._agentPulseTimer);
    el._agentPulseTimer = setTimeout(() => {
      el._agentPulseTimer = null;
      this.js().removeClass(el, "editing-agent-pulse");
      this.js().removeAttribute(el, "style");
    }, AGENT_PULSE_MS);
  },

  // A participant that just joined: its chip pulses a few times.
  pulseJoin(id) {
    const chip = this.presenceChip(id);
    if (!chip) return;
    this.js().addClass(chip, "editing-join-pulse");
    setTimeout(() => {
      const current = this.presenceChip(id);
      if (current) this.js().removeClass(current, "editing-join-pulse");
    }, JOIN_PULSE_MS);
  },

  onRemoteCursor({ participant_id, name, kind, position, color }) {
    if (!participant_id || (kind !== "pointer" && kind !== "caret")) return;
    if (position) this.markActive(participant_id);
    let participant = this.remote.get(participant_id);
    if (!participant) {
      participant = { name, color, pointer: null, caret: null, pointerAt: 0, pointerEl: null, caretEl: null };
      this.remote.set(participant_id, participant);
    }
    participant.name = name;
    participant.color = color;
    participant[kind] = position || null;
    if (kind === "pointer") participant.pointerAt = Date.now();
    this.scheduleLayout();
  },

  dropParticipant(id) {
    const participant = this.remote.get(id);
    if (!participant) return;
    if (participant.pointerEl) participant.pointerEl.remove();
    if (participant.caretEl) participant.caretEl.remove();
    this.remote.delete(id);
  },

  scheduleLayout() {
    if (this.layoutFrame) return;
    this.layoutFrame = requestAnimationFrame(() => {
      this.layoutFrame = null;
      this.layout();
    });
  },

  // Places every remote pointer and caret; hands the Lua editors theirs.
  layout() {
    const overlay = this.overlay();
    if (!overlay) return;
    const box = overlay.getBoundingClientRect();
    const lua = new Map();

    for (const [id, participant] of this.remote) {
      this.placePointer(overlay, box, id, participant);
      this.placeCaret(overlay, box, id, participant, lua);
    }

    this.sendLuaCarets(lua);
  },

  ensure(overlay, participant, id, kind) {
    const key = kind === "pointer" ? "pointerEl" : "caretEl";
    let el = participant[key];
    if (el && (el.dataset.name !== participant.name || el.dataset.color !== participant.color)) {
      el.remove();
      el = null;
    }
    if (!el || !el.isConnected) {
      el = (kind === "pointer" ? makePointer : makeCaret)(safeId(id), participant.name, participant.color);
      el.dataset.name = participant.name;
      el.dataset.color = participant.color;
      overlay.appendChild(el);
      participant[key] = el;
      if (kind === "pointer") {
        // The arrow takes the label's background colour (a class).
        const label = el.querySelector("span");
        el.querySelector("svg").style.color = getComputedStyle(label).backgroundColor;
      }
    }
    return el;
  },

  hide(el) {
    if (el) el.style.display = "none";
  },

  placePointer(overlay, box, id, participant) {
    const position = participant.pointer;
    if (!position) return this.hide(participant.pointerEl);
    const el = findTarget(this.el, position);
    if (!visible(el)) return this.hide(participant.pointerEl);

    const rect = el.getBoundingClientRect();
    const x = rect.left + position.rx * rect.width - box.left;
    const y = rect.top + position.ry * rect.height - box.top;
    const pointer = this.ensure(overlay, participant, id, "pointer");
    pointer.style.transform = `translate(${Math.round(x)}px, ${Math.round(y)}px)`;
    pointer.style.display = "block";
  },

  placeCaret(overlay, box, id, participant, lua) {
    const position = participant.caret;
    if (!position) return this.hide(participant.caretEl);
    const fieldEl = findTarget(this.el, position);
    const control = fieldEl && textControls(fieldEl)[position.input || 0];
    if (!control) return this.hide(participant.caretEl);

    // The Lua editor draws its own (its textarea is hidden while it runs).
    if (luaTextarea(control) && control.hidden) {
      if (!lua.has(control)) lua.set(control, []);
      lua.get(control).push({ participant_id: id, name: participant.name, color: participant.color, offset: position.offset });
      return this.hide(participant.caretEl);
    }

    if (!visible(control)) return this.hide(participant.caretEl);
    const at = caretInControl(control, position.offset);
    if (!at) return this.hide(participant.caretEl);

    const rect = control.getBoundingClientRect();
    const caret = this.ensure(overlay, participant, id, "caret");
    const x = rect.left + at.left - box.left - 1;
    const y = rect.top + at.top - box.top;
    caret.style.height = `${Math.round(at.height)}px`;
    caret.style.transform = `translate(${Math.round(x)}px, ${Math.round(y)}px)`;
    caret.style.display = "block";
  },

  sendLuaCarets(lua) {
    const send = (textarea, carets) => {
      const json = JSON.stringify(carets);
      if (this.luaSent.get(textarea) === json) return;
      if (carets.length === 0) this.luaSent.delete(textarea);
      else this.luaSent.set(textarea, json);
      // Kept on the element too, for an editor that opens later.
      textarea.editingRemoteCarets = carets;
      textarea.dispatchEvent(new CustomEvent("editing:remote-carets", { detail: carets }));
    };

    for (const textarea of Array.from(this.luaSent.keys())) {
      if (!lua.has(textarea)) {
        if (textarea.isConnected) send(textarea, []);
        else this.luaSent.delete(textarea);
      }
    }
    for (const [textarea, carets] of lua) send(textarea, carets);
  },
};

export default EditingFocus;
