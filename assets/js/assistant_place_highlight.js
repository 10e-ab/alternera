// The highlight on the place the assistant will be told about
// (assets/js/assistant_place.js): a thin outline around the field, or the
// part of the page the innermost crumb names, shown only while the
// assistant is active — the focus is in its panel (#assistant-sidebar) or
// the mouse is over the place chip. It shows what the chip says, on the
// page, once the real focus has left it.
//
// One box laid over the page (`.alternera-place-highlight`, fixed, no
// pointer events), placed on the element's rectangle. Nothing is written on
// the element itself: LiveView puts an element's attributes back as the
// server renders them, so a class there would blink off. The box follows
// scrolling and resizing (the window's, the element's and the page's) only
// while it shows, cut to what the element's
// scrolling ancestors let through, and kept off the navbar and the
// assistant's panel. Nothing goes to the server.

import { onPlace, placeElement } from "./assistant_place.js";

const SIDEBAR = "#assistant-sidebar";
const HEADER = "body > header, header.sticky";
const PAD = 3;

let box = null;
let focused = false;
let hovered = false;
let frame = null;
let following = false;
let observed = null;
const resizes = typeof ResizeObserver === "function" ? new ResizeObserver(() => schedule()) : null;

function ensureBox() {
  if (box && box.isConnected) return box;
  box = document.createElement("div");
  box.className = "alternera-place-highlight";
  box.setAttribute("aria-hidden", "true");
  box.hidden = true;
  document.body.appendChild(box);
  return box;
}

// The part of `rect` padded by `pad` that is left inside every rectangle in
// `clips` and the viewport ({width, height}), with what lies above `top` and
// right of `right` cut off; null when less than 4 pixels either way is left.
export function clipRect(rect, { clips = [], top: minTop = 0, right: maxRight = Infinity, viewport, pad = PAD }) {
  let top = rect.top - pad;
  let left = rect.left - pad;
  let bottom = rect.bottom + pad;
  let right = rect.right + pad;

  for (const c of clips) {
    top = Math.max(top, c.top);
    left = Math.max(left, c.left);
    bottom = Math.min(bottom, c.bottom);
    right = Math.min(right, c.right);
  }

  top = Math.max(top, minTop, 0);
  left = Math.max(left, 0);
  bottom = Math.min(bottom, viewport.height);
  right = Math.min(right, maxRight, viewport.width);

  return bottom - top < 4 || right - left < 4 ? null : { top, left, width: right - left, height: bottom - top };
}

// What of `el` can be seen: its rectangle cut by every ancestor that clips
// its overflow, the navbar and the assistant's panel.
function visibleRect(el) {
  const clips = [];
  for (let a = el.parentElement; a && a !== document.body; a = a.parentElement) {
    const style = getComputedStyle(a);
    if (style.overflowX === "visible" && style.overflowY === "visible") continue;
    clips.push(a.getBoundingClientRect());
  }

  const header = document.querySelector(HEADER);
  const sidebar = document.querySelector(SIDEBAR);
  const panel = sidebar && sidebar.offsetParent !== null ? sidebar.getBoundingClientRect() : null;

  return clipRect(el.getBoundingClientRect(), {
    clips,
    top: header ? header.getBoundingClientRect().bottom : 0,
    right: panel && panel.width > 0 ? panel.left : Infinity,
    viewport: { width: window.innerWidth, height: window.innerHeight },
  });
}

function draw() {
  frame = null;
  const el = (focused || hovered) && placeElement();
  const rect = el && visibleRect(el);
  const b = ensureBox();
  if (!rect) {
    b.hidden = true;
    follow(false);
    return;
  }
  b.style.top = `${rect.top}px`;
  b.style.left = `${rect.left}px`;
  b.style.width = `${rect.width}px`;
  b.style.height = `${rect.height}px`;
  b.hidden = false;
  follow(true);
  // The element growing or shrinking (a panel opening under it) moves it.
  if (resizes && observed !== el) {
    resizes.disconnect();
    resizes.observe(el);
    resizes.observe(document.body);
    observed = el;
  }
}

function schedule() {
  if (frame === null) frame = requestAnimationFrame(draw);
}

// Scrolling and resizing move the box only while it shows.
function follow(on) {
  if (on === following) return;
  following = on;
  if (on) {
    document.addEventListener("scroll", schedule, { capture: true, passive: true });
    window.addEventListener("resize", schedule, { passive: true });
  } else {
    document.removeEventListener("scroll", schedule, { capture: true });
    window.removeEventListener("resize", schedule);
    if (resizes) resizes.disconnect();
    observed = null;
  }
}

function inSidebar(node) {
  return node instanceof Element && Boolean(node.closest(SIDEBAR));
}

// The chip's hook says when the mouse is over it.
export function hoverPlaceChip(on) {
  hovered = on;
  schedule();
}

export function initPlaceHighlight() {
  document.addEventListener(
    "focusin",
    (event) => {
      focused = inSidebar(event.target);
      schedule();
    },
    true,
  );
  document.addEventListener(
    "focusout",
    (event) => {
      // Focus leaving the page or going nowhere (relatedTarget null) while
      // it was in the panel: the window lost focus, keep the state.
      if (event.relatedTarget && !inSidebar(event.relatedTarget)) {
        focused = false;
        schedule();
      }
    },
    true,
  );
  // A click outside on something that takes no focus.
  document.addEventListener(
    "pointerdown",
    (event) => {
      if (!inSidebar(event.target)) {
        focused = false;
        schedule();
      }
    },
    true,
  );
  onPlace(schedule);
  // A navigation can take the element away.
  window.addEventListener("phx:page-loading-stop", schedule);
}
