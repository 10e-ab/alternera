// The assistant's place: where in the app the user last was, which a
// message to the assistant carries (AlterneraProxy.Assistant.PageContext,
// `place`). It lives in this browser: nothing goes to the server until the
// message is sent, when the AssistantPlace hook puts it in the form.
//
// A place is read from what the page already says about itself, on every
// screen alike, walking up from the element the user clicked or focused
// (pointerdown and focusin on the document, capture):
//
//   * crumbs: the heading that introduces each part the element is in (a
//     heading, or a header holding one, before it among its siblings), a
//     panel's `aria-label` (an aside, a section, a dialog), and the item
//     selected in a tab bar, side nav or segmented control before it
//     (`.alternera-tab-active`, `aria-current`, `aria-selected`,
//     `aria-checked`, `aria-pressed`), outermost first, under the page's
//     title or the Workbench tab's;
//   * field: the label of the control the user is in (its <label>,
//     `aria-labelledby`, `aria-label`), never its value;
//   * ids: the `data-place` tokens ("step:respond exchange:<id>") of the
//     elements around it, the one way a screen names the record it shows;
//   * lines: the lines a code editor's selection covers, its DOM event
//     "alternera:code-lines" {from, to} (LuaEditor, YamlText).
//
// A crumb or field whose text comes from inside a `[data-place-private]`
// region (a viewer of recorded traffic) is marked `p`: the server leaves them out where the
// tenant does not let the assistant read traffic. Text is cut to 60
// characters; action buttons, icons, badges, timings and
// `[data-place-skip]` are left out of it.
//
// A spot inside the assistant's own panel (#assistant-sidebar) leaves the
// place as it was: clicking into the message box must not lose it. `key`
// is the Workbench tab the place is in (`[data-workbench-item]`), null on
// the page; the server drops a place whose key is not the tab in focus.
//
// A place shows only while the element it was read from (by its DOM id, the
// nearest one with an id) is on screen: one hidden (another Workbench tab,
// a closed panel) is not offered, but kept. A place on the page (not in a
// Workbench tab, which stays open above every page) shows only on the
// path it was read on, too: the nearest id can be one the layout keeps
// from page to page, which would offer the flow editor's place on the
// pipelines list. The user's × drops it until
// they go somewhere else. `onPlace(listener)` hears what is offered (a
// place or null) whenever it changes; `currentPlace()` reads it.

const SIDEBAR = "#assistant-sidebar";
const TEXT_MAX = 60;
const CRUMBS_MAX = 10;
const IDS_MAX = 6;

const HEADING = "h1, h2, h3, h4, h5, h6, [role=heading], .alternera-flow-details-heading";
const SECTIONING = new Set(["SECTION", "ARTICLE", "ASIDE", "FORM", "FIELDSET", "UL", "OL", "TABLE", "NAV"]);
const LABELLED = "aside, section, [role=region], [role=dialog], dialog";
const SELECTED = [
  ".alternera-tab-active",
  "[aria-current=page]",
  "[aria-current=true]",
  "[aria-current=step]",
  "[role=tab][aria-selected=true]",
  ".alternera-segmented [aria-checked=true]",
  ".alternera-segmented [aria-pressed=true]",
].join(", ");
// What a label is not: action buttons (a collapse toggle that holds the
// title stays), icons, badges and pills, timings.
const LEFT_OUT = [
  ".alternera-btn",
  ".alternera-icon-btn",
  "svg",
  "script",
  "style",
  "kbd",
  "[aria-hidden=true]",
  "[class*=alternera-pill]",
  "[class*=alternera-badge]",
  ".tabular-nums",
  "[data-place-skip]",
  "[hidden]",
].join(", ");
const CONTROL = "input, select, textarea, [contenteditable=true], [role=textbox], [role=combobox]";

let place = null;
let anchorId = null;
// The URL path a place on the page was read on.
let placePath = null;
// The element the place points at, for the highlight: the field, else the
// part the innermost crumb names.
let spot = null;
let dismissed = false;
let offered = "null";

const listeners = new Set();

function workbenchKey(el) {
  const item = el.closest("[data-workbench-item]");
  return item ? item.dataset.workbenchItem : null;
}

function visible(el) {
  if (!el || !el.isConnected) return false;
  // A box of its own it has not (a LiveView's root): its children's.
  if (getComputedStyle(el).display === "contents") return [...el.children].some(visible);
  if (typeof el.checkVisibility === "function") return el.checkVisibility();
  return el.offsetParent !== null;
}

// An element's own words: its text without buttons, icons and badges,
// collapsed and cut.
function words(el) {
  if (!el) return "";
  const copy = el.cloneNode(true);
  copy.querySelectorAll(LEFT_OUT).forEach((part) => part.remove());
  // A required field's marker is not part of its name.
  const text = (copy.textContent || "").replace(/\s+/g, " ").trim().replace(/\s*\*$/, "");
  return text.length > TEXT_MAX ? `${text.slice(0, TEXT_MAX - 1)}…` : text;
}

function labelledBy(el) {
  const ids = el.getAttribute("aria-labelledby");
  if (!ids) return "";
  return ids
    .split(/\s+/)
    .map((id) => words(document.getElementById(id)))
    .filter(Boolean)
    .join(" ");
}

// The label of a control: what a screen reader would name it.
function fieldName(control) {
  const fromLabel = control.labels && control.labels.length > 0 ? words(control.labels[0]) : "";
  const name =
    fromLabel ||
    labelledBy(control) ||
    (control.getAttribute("aria-label") || "").trim() ||
    (control.getAttribute("title") || "").trim();
  if (name) return name.length > TEXT_MAX ? `${name.slice(0, TEXT_MAX - 1)}…` : name;
  // A name attribute: its last part ("test[mock][0][body]" is body).
  const attr = control.getAttribute("name") || "";
  const parts = attr.match(/[A-Za-z][\w-]*/g);
  return parts ? parts[parts.length - 1] : "";
}

// The heading a sibling before the element gives: a heading itself, or a
// header that holds one; a section of its own does not introduce this one.
// A header holds a heading and nothing that is a part of its own: no
// section, list, form, table or nav, and no selected item (a side nav's
// group headings do not introduce the page beside it).
const PARTS = [...SECTIONING].map((tag) => tag.toLowerCase()).join(", ");

function siblingHeading(sibling) {
  if (sibling.matches(HEADING)) return sibling;
  if (SECTIONING.has(sibling.tagName) || sibling.matches("[role=tablist], [data-tabs-nav]")) return null;
  if (sibling.querySelector(`${PARTS}, [role=tablist], [data-tabs-nav], ${SELECTED}`)) return null;
  const inside = sibling.querySelectorAll(HEADING);
  return inside.length > 0 ? inside[inside.length - 1] : null;
}

// Whether text read from `el` is recorded traffic.
function privateText(el) {
  return Boolean(el.closest("[data-place-private]"));
}

// Walks up from `target`: crumbs innermost first, then reversed. Each is
// private when the element its text came from is in a traffic viewer.
function crumbsOf(target, stop) {
  const crumbs = [];
  let region = null;
  let child = target;

  for (let el = target.parentElement; el && el !== stop && el !== document.body; el = el.parentElement) {
    // The heading, and the selected tab or nav item, before the part the
    // element is in.
    let heading = null;
    let selected = null;
    for (let sib = child.previousElementSibling; sib; sib = sib.previousElementSibling) {
      if (!heading) {
        const h = siblingHeading(sib);
        if (h && visible(h) && words(h)) heading = h;
      }
      if (!selected) {
        const s = sib.matches(SELECTED) ? sib : sib.querySelector(SELECTED);
        if (s && visible(s) && words(s)) selected = s;
      }
      if (heading && selected) break;
    }
    if (heading) crumbs.push({ t: words(heading), p: privateText(heading) });
    if (selected) crumbs.push({ t: words(selected), p: privateText(selected) });
    if ((heading || selected) && !region) region = el;

    if (el.matches(LABELLED)) {
      const label = labelledBy(el) || (el.getAttribute("aria-label") || "").trim();
      if (label) {
        crumbs.push({ t: label.length > TEXT_MAX ? `${label.slice(0, TEXT_MAX - 1)}…` : label, p: privateText(el) });
        if (!region) region = el;
      }
    }

    child = el;
  }

  return { crumbs: crumbs.reverse(), region };
}

function rootCrumb(target) {
  const key = workbenchKey(target);
  if (key) {
    const tab = document.querySelector(`[data-workbench-tab="${CSS.escape(key)}"]`);
    const text = words(tab);
    if (text) return text;
  }
  const title = (document.title || "").split(" · Alternera Proxy")[0].trim();
  return title.length > TEXT_MAX ? `${title.slice(0, TEXT_MAX - 1)}…` : title;
}

function idsOf(target) {
  const ids = [];
  for (let el = target; el && el !== document.body; el = el.parentElement) {
    const tokens = (el.dataset && el.dataset.place) || "";
    for (const token of tokens.split(/\s+/).reverse()) {
      if (/^[a-z][a-z_-]{0,20}:[\w:./-]{1,120}$/.test(token) && !ids.includes(token)) ids.push(token);
    }
  }
  return ids.slice(0, IDS_MAX).reverse();
}

// The place `target` is in, or null when there is nothing to say.
// The crumbs a place keeps, outermost first: each name once, where it
// first stands (a page titled Pipelines whose filter panel is headed
// Pipelines reads "Pipelines › Executions", not "Pipelines › Executions ›
// Pipelines"); the page's or tab's title (`root`) first, always, then the
// innermost that fit.
export function keptCrumbs(crumbs, root) {
  const inner = crumbs.filter(
    (c, i, all) => c.t !== root && all.findIndex((d) => d.t === c.t) === i,
  );

  return root
    ? [{ t: root, p: false }, ...inner.slice(-(CRUMBS_MAX - 1))]
    : inner.slice(-CRUMBS_MAX);
}

function placeOf(target) {
  if (!(target instanceof Element) || target === document.body) return null;
  const stop = target.closest("[data-workbench-item]");

  const { crumbs, region } = crumbsOf(target, stop);
  const kept = keptCrumbs(crumbs, rootCrumb(target));

  const control = target.closest(CONTROL);
  const fieldText = control && control.type !== "hidden" ? fieldName(control) : "";
  const field = fieldText ? { t: fieldText, p: privateText(control) } : null;

  const ids = idsOf(target);
  if (kept.length === 0 && !field && ids.length === 0) return null;

  const anchor = target.id ? target : target.closest("[id]");
  // A code editor's box, not its content's.
  const fieldEl = control && field ? control.closest(".cm-editor") || control : null;
  return {
    anchor: anchor ? anchor.id : null,
    spot: fieldEl || region || stop || null,
    place: {
      key: workbenchKey(target),
      crumbs: kept,
      field,
      ids,
    },
  };
}

function same(a, b) {
  return JSON.stringify(a) === JSON.stringify(b);
}

function announce() {
  const current = currentPlace();
  const json = JSON.stringify(current);
  if (json === offered) return;
  offered = json;
  for (const listener of listeners) listener(current);
}

export function currentPlace() {
  if (!place || dismissed) return null;
  if (anchorId && !visible(document.getElementById(anchorId))) return null;
  if (place.key === null && placePath !== window.location.pathname) return null;
  return place;
}

// The element the offered place points at, or null.
export function placeElement() {
  return currentPlace() && spot && spot.isConnected && visible(spot) ? spot : null;
}

export function dismissPlace() {
  dismissed = true;
  announce();
}

export function onPlace(listener) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

// A short label for the place, as the server writes it on the message
// (PageContext.place_label/1): the last three crumbs, the field, the lines.
export function placeLabel(p) {
  if (!p) return "";
  const parts = p.crumbs.slice(-3).map((c) => c.t);
  if (p.field) parts.push(p.field.t);
  let label = parts.join(" › ");
  if (p.lines) label += p.lines.from === p.lines.to ? ` · line ${p.lines.from}` : ` · lines ${p.lines.from}–${p.lines.to}`;
  return label;
}

// The whole place, for the chip's tooltip.
export function placeTitle(p) {
  if (!p) return "";
  const parts = p.crumbs.map((c) => c.t);
  if (p.field) parts.push(`field ${p.field.t}`);
  return parts.join(" › ");
}

function moveTo(found, lines) {
  const next = { ...found.place };
  if (lines) next.lines = lines;
  // The same spot again keeps its lines: a click back into the code
  // editor before its selection reports must not drop them.
  else if (place && place.lines && same({ ...place, lines: undefined }, next)) next.lines = place.lines;
  if (!same(next, place)) dismissed = false;
  anchorId = found.anchor;
  placePath = window.location.pathname;
  spot = found.spot;
  place = next;
  announce();
}

function inSidebar(target) {
  return target instanceof Element && target.closest(SIDEBAR);
}

let settle = null;

function onEnter(event) {
  if (inSidebar(event.target)) return;
  const found = placeOf(event.target);
  if (found) moveTo(found, null);
  // A click can close a panel or switch a tab once the server answers.
  clearTimeout(settle);
  settle = setTimeout(announce, 400);
  announce();
}

// A code editor's lines: read the place from what has the focus (the
// editor's content, which carries its label), else the event's element.
function onLines(event) {
  const detail = event.detail;
  if (!detail || !Number.isInteger(detail.from) || !Number.isInteger(detail.to)) return;
  const active = document.activeElement;
  const from = active && active !== document.body && !inSidebar(active) ? active : event.target;
  const found = placeOf(from);
  if (found) moveTo(found, { from: detail.from, to: detail.to });
}

export function initAssistantPlace() {
  document.addEventListener("pointerdown", onEnter, true);
  document.addEventListener("focusin", onEnter, true);
  document.addEventListener("alternera:code-lines", onLines, true);
  window.addEventListener("phx:page-loading-stop", () => setTimeout(announce, 0));
}
