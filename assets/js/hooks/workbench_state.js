// The Workbench's browser-side logic as plain functions: no DOM, no storage
// (`workbench.js`, the Workbench hook, does both). Tested on its own with
// `node --test assets/js/hooks/workbench_state.test.mjs`.
//
// The server holds the tabs (AlterneraWeb.WorkbenchLive). The browser
// keeps only what a reload needs to ask for them again, in sessionStorage
// under STORAGE_KEY:
//
//   {
//     user:          the id of the user whose tabs these are,
//     items:         [{key, tenant_id, pane}], in tab order (the panes'
//                    tree order; pane 0 to MAX_PANES - 1),
//     selected:      the focused pane's selected key | null,
//     minimised:     whether the Workbench was minimised,
//     pinned:        whether its frame was pinned (a second tab had opened),
//     layout:        the panes' tree: a pane's index, or
//                    {split: "right" | "down", ratio, children: [two
//                    layouts]}, ratio being the first child's share (its
//                    divider) in [MIN_RATIO, MAX_RATIO]; null for none,
//     split:         the root's orientation, "right" | "down" | null,
//     focused:       the focused pane's index,
//     pane_selected: each pane's selected key,
//     workbench:     the named Workbench shown, {id, name}, or null for
//                    Scratch (`AlterneraWeb.Workbench.Saved`),
//     scratch:       Scratch's tabs while a named Workbench shows (items to
//                    pane_selected as above, no user), or null
//   }
//
// A copy written before the layout was a tree has no `layout` and at most
// two panes, laid out by `split` alone, with the divider's `ratio` beside
// them (which the browser alone kept then). `fromStored` hands both on, so
// the server can still read it (`Tabs.restored/2`).
//
// and, under PIN_STORAGE_KEY, where the pinned frame's top edge is, which
// only the browser knows (the hook measures it): {user, top}.
//
// A copy written for another user (a sign-out and another sign-in in the
// same browser tab) is ignored.

import { normalizeTop } from "./modal_pin_state.js";

export const STORAGE_KEY = "alternera-workbench";
export const PIN_STORAGE_KEY = "alternera-workbench-pin";
export const CHOICE_STORAGE_KEY = "alternera-workbench-choice";

// What the server pushes on every change (`Tabs.to_storage/1`), stamped
// with the user's id, as stored.
export function toStored(userId, payload) {
  return {
    user: String(userId),
    ...normalizeTabs(payload),
    workbench: normalizeWorkbench(payload && payload.workbench),
    scratch: normalizeScratch(payload && payload.scratch),
    none: Boolean(payload && payload.none),
  };
}

// Whether No Workbench is chosen: what this browser tab says (`raw`, its
// stored copy), else the user's last choice in any (`lastRaw`).
export function noneChosen(raw, lastRaw, userId) {
  const own = parseOwn(raw, userId);
  if (own) return own.none === true;
  return parseOwn(lastRaw, userId)?.none === true;
}

// The last choice as stored for the user's next browser tab.
export function lastChoice(userId, payload) {
  return { user: String(userId), none: Boolean(payload && payload.none) };
}

function parseOwn(raw, userId) {
  try {
    const parsed = JSON.parse(raw);
    return parsed && String(parsed.user) === String(userId) ? parsed : null;
  } catch (_e) {
    return null;
  }
}

// The named Workbench shown ({id, name}), or null for Scratch.
function normalizeWorkbench(workbench) {
  if (!workbench || typeof workbench.id !== "string" || workbench.id === "") return null;
  return { id: workbench.id, name: typeof workbench.name === "string" ? workbench.name : "" };
}

// Scratch's tabs, kept while a named Workbench shows, or null for none.
function normalizeScratch(scratch) {
  if (!scratch || typeof scratch !== "object") return null;
  const tabs = normalizeTabs(scratch);
  return tabs.items.length === 0 ? null : tabs;
}

// The tabs of one Workbench, as `Tabs.to_storage/1` gives them.
function normalizeTabs(payload) {
  return {
    items: normalizeItems(payload && payload.items),
    selected: (payload && typeof payload.selected === "string" && payload.selected) || null,
    minimised: Boolean(payload && payload.minimised),
    pinned: Boolean(payload && payload.pinned),
    layout: normalizeLayout(payload && payload.layout),
    split: normalizeSplit(payload && payload.split),
    focused: normalizePane(payload && payload.focused),
    pane_selected: normalizePaneSelected(payload && payload.pane_selected),
  };
}

// The most panes there can be (`Tabs.max_panes/0`).
export const MAX_PANES = 4;

function normalizeSplit(split) {
  return split === "right" || split === "down" ? split : null;
}

function normalizePane(pane) {
  return Number.isInteger(pane) && pane >= 0 && pane < MAX_PANES ? pane : 0;
}

function normalizePaneSelected(keys) {
  if (!Array.isArray(keys)) return [];
  return keys
    .slice(0, MAX_PANES)
    .map((key) => (typeof key === "string" && key !== "" ? key : null));
}

// A layout as kept: the same tree with each ratio within bounds (half and
// half when it is not a number), or null when it is not a tree of at most
// MAX_PANES distinct panes.
export function normalizeLayout(layout) {
  const seen = new Set();
  const read = (node, depth) => {
    if (Number.isInteger(node)) {
      if (node < 0 || node >= MAX_PANES || seen.has(node)) return undefined;
      seen.add(node);
      return node;
    }
    if (!node || typeof node !== "object" || depth >= MAX_PANES - 1) return undefined;
    const split = normalizeSplit(node.split);
    if (!split || !Array.isArray(node.children) || node.children.length !== 2) return undefined;
    const first = read(node.children[0], depth + 1);
    const second = read(node.children[1], depth + 1);
    if (first === undefined || second === undefined) return undefined;
    return { split, ratio: normalizeRatio(node.ratio) ?? DEFAULT_RATIO, children: [first, second] };
  };
  const tree = read(layout, 0);
  return tree === undefined ? null : tree;
}

// The pinned frame's top for `userId`, as stored.
export function pinToStored(userId, top) {
  return { user: String(userId), top: normalizeTop(top) };
}

// The pinned frame's top for `userId` from its raw JSON, or null when there
// is none, it is unreadable or another user's.
export function pinFromStored(raw, userId) {
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw);
    if (!parsed || String(parsed.user) !== String(userId)) return null;
    return normalizeTop(parsed.top);
  } catch (_e) {
    return null;
  }
}

// The stored copy for `userId`, from its raw JSON, as the server's `init`
// takes it ({items, selected, minimised, pinned, layout, split, focused,
// pane_selected}, and an older copy's `ratio`); null when there is none,
// it is unreadable, empty or another user's.
export function fromStored(raw, userId) {
  if (!raw) return null;
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (_e) {
    return null;
  }
  if (!parsed || typeof parsed !== "object") return null;
  if (String(parsed.user) !== String(userId)) return null;

  const items = normalizeItems(parsed.items);
  const workbench = normalizeWorkbench(parsed.workbench);
  const scratch = normalizeScratch(parsed.scratch);
  if (items.length === 0 && !workbench && !scratch) return null;

  return {
    items,
    workbench,
    scratch,
    selected: typeof parsed.selected === "string" ? parsed.selected : null,
    minimised: parsed.minimised === true,
    pinned: parsed.pinned === true,
    layout: normalizeLayout(parsed.layout),
    split: normalizeSplit(parsed.split),
    focused: normalizePane(parsed.focused),
    pane_selected: normalizePaneSelected(parsed.pane_selected),
    ratio: normalizeRatio(parsed.ratio),
  };
}

// What a page load does with the stored tabs. A reload, or Back and Forward
// into the page, puts things back as they were. Any other load came for this
// URL (a link, an address typed), so the page shows, the tabs minimised.
export function forLoad(stored, navigationType) {
  if (!stored || navigationType !== "navigate") return stored;
  return { ...stored, minimised: true };
}

function normalizeItems(items) {
  if (!Array.isArray(items)) return [];
  return items
    .filter((item) => item && typeof item.key === "string" && item.key !== "")
    .map((item) => ({
      key: item.key,
      tenant_id: typeof item.tenant_id === "string" ? item.tenant_id : null,
      pane: normalizePane(item.pane),
    }));
}

// ---- The panes -----------------------------------------------------------

// A split's first child's share of it, kept between these bounds so
// neither child is dragged out of sight; half and half by default (and on
// a double-click on the divider). The server keeps the same bounds
// (`Tabs.normalize_ratio/1`).
export const MIN_RATIO = 0.15;
export const MAX_RATIO = 0.85;
export const DEFAULT_RATIO = 0.5;

// A ratio as kept: a number within the bounds (clamped), or null when it
// is not a number.
export function normalizeRatio(ratio) {
  if (typeof ratio !== "number" || !Number.isFinite(ratio)) return null;
  return Math.min(MAX_RATIO, Math.max(MIN_RATIO, Math.round(ratio * 1000) / 1000));
}

// The ratio a pointer at `point` ({x, y}) gives the divider of a split
// laid out in `rect` ({left, top, width, height}): across for "right", down
// for "down".
export function ratioAt(rect, point, split) {
  const share =
    split === "down" ? (point.y - rect.top) / rect.height : (point.x - rect.left) / rect.width;
  return normalizeRatio(share) ?? DEFAULT_RATIO;
}

// Where a tab dropped at `point` ({x, y}) goes in a strip: its index among
// the strip's other tabs, whose boxes are `rects` ({left, right, top,
// bottom}) in order (the dragged tab left out). The strip wraps, so a tab
// is before the point when its row is above the point, or when it is on
// the point's row and its middle is left of it.
export function dropIndex(rects, point) {
  let index = 0;
  rects.forEach((rect, i) => {
    const rowAbove = point.y >= rect.bottom;
    const sameRow = point.y >= rect.top && point.y < rect.bottom;
    if (rowAbove || (sameRow && point.x > (rect.left + rect.right) / 2)) index = i + 1;
  });
  return index;
}

// The item a clicked element asks the Workbench to open: the value of the
// nearest `data-workbench-open` on a link or a button, or null.
// Whether a click is a plain one: the main button, no modifier. A
// Cmd/Ctrl/Shift/Alt or other-button click on a link is the browser's (a
// new tab or window), so the Workbench leaves it alone.
export function plainClick(e) {
  return Boolean(e) && (e.button === undefined || e.button === 0) &&
    !e.metaKey && !e.ctrlKey && !e.shiftKey && !e.altKey;
}

// Whether the Workbench asks before this click on a tenant switcher's row
// (`link`): it leaves `tenant`, the one its unsaved tabs are in, in this
// browser tab.
export function asksTenantSwitch(e, link, tenant) {
  return Boolean(tenant && link) && plainClick(e) && link.dataset.tenantSwitch !== tenant;
}

export function itemToOpen(el) {
  if (!el || typeof el.closest !== "function") return null;
  const opener = el.closest("a[data-workbench-open], button[data-workbench-open]");
  if (!opener) return null;
  const item = opener.getAttribute("data-workbench-open");
  return item ? item : null;
}

// Where the page behind goes once its item is open as a tab, so that the item
// is not there twice: the page the user came from, with its filters, or else
// the list the item belongs to. Never to another tenant, which would put the
// tab aside: a page of another is passed over, and the list gets this one's.
// An address without a tenant is in `ownTenant`, the user's own. Nor to a page
// that makes something new (`/tests/new`, `/pipelines/new/flow`): what it made
// may be this item, and it would be there again, empty.
export function pageBehind(here, cameFrom, list, ownTenant = null) {
  const at = new URL(here);
  const tenant = at.searchParams.get("tenant_id");
  const tenantOf = (url) => url.searchParams.get("tenant_id") || ownTenant || null;
  if (cameFrom) {
    const from = new URL(cameFrom, here);
    const makesNew = from.pathname.split("/").includes("new");
    if (from.pathname !== at.pathname && !makesNew && tenantOf(from) === tenantOf(at)) {
      return from.pathname + from.search;
    }
  }
  if (!list) return null;
  const to = new URL(list, here);
  if (tenant && !to.searchParams.has("tenant_id")) to.searchParams.set("tenant_id", tenant);
  return to.pathname + to.search;
}

// Whether a click on `el` follows a live link (`<.link navigate>` or
// `patch`), which moves the page behind: inside the Workbench, that page is
// where a dialog of its own opens, so the Workbench minimises.
export function followsLiveLink(el) {
  if (!el || typeof el.closest !== "function") return false;
  const link = el.closest("a[data-phx-link]");
  return Boolean(link);
}

// Where each tab's scroll areas were, so a tab drawn again (switched back
// to, moved to another pane, or the Workbench restored) opens where it
// was left: the area that scrolls the tab (the frame's body, or its pane's)
// and the areas inside it (an editor's columns, a code editor). The area
// that scrolls the tab is named CONTAINER_PATH; one inside is named by its
// path of child indexes from the tab's own root element (`scrollPath`),
// which is the same for the same tab drawn again in either pane; `memory`
// is {tabKey: {path: {top, left}}}.

export const CONTAINER_PATH = "^";

// The child indexes from `root` down to `el`, as a string, or null when
// `el` is not inside `root`.
export function scrollPath(root, el) {
  const path = [];
  let node = el;
  while (node && node !== root) {
    const parent = node.parentElement;
    if (!parent) return null;
    path.unshift(Array.prototype.indexOf.call(parent.children, node));
    node = parent;
  }
  return node === root ? path.join(".") : null;
}

// The element at `path` under `root`, or null when the tree differs.
export function followPath(root, path) {
  if (path === "") return root;
  let node = root;
  for (const index of path.split(".")) {
    node = node && node.children[Number(index)];
    if (!node) return null;
  }
  return node;
}

// `memory` with `key`'s area `path` at (`top`, `left`); an area back at
// the top-left is forgotten.
export function rememberScroll(memory, key, path, top, left) {
  const areas = { ...(memory[key] || {}) };
  if (top > 0 || left > 0) areas[path] = { top, left };
  else delete areas[path];
  return { ...memory, [key]: areas };
}

// `memory` without the tabs that are no longer open (`openKeys`).
export function forgetClosed(memory, openKeys) {
  const open = new Set(openKeys);
  return Object.fromEntries(Object.entries(memory).filter(([key]) => open.has(key)));
}

// ---- Back and Forward between tabs ------------------------------------------

// The fields of a history entry's state that hold the Workbench tab it
// shows and its step, which orders the entries the Workbench made so a
// popstate tells Back from Forward. The rest of the state is LiveView's
// (type, id, position, scroll) and is kept as it is.
export const HISTORY_FIELD = "workbenchTab";
export const STEP_FIELD = "workbenchStep";

// The tab a history entry's state names, or null for the page (an entry
// of a page navigation, one marked with the page, or one a browser left
// without state).
export function historyKey(state) {
  const key = state && typeof state === "object" ? state[HISTORY_FIELD] : null;
  return typeof key === "string" && key !== "" ? key : null;
}

// The step a history entry's state carries, or null.
export function historyStep(state) {
  const step = state && typeof state === "object" ? state[STEP_FIELD] : null;
  return Number.isFinite(step) ? step : null;
}

// A move from `from` (a tab, or null for the page) to tab `to` at `step`:
// the current entry's state marked with `from` (step `step`; the page's
// carries no tab), and the state of the new entry for `to` (`step + 1`),
// each a copy of the current one so LiveView reads the same page from
// both.
export function historyEntries(state, from, to, step) {
  const { [HISTORY_FIELD]: _tab, ...base } = state && typeof state === "object" ? state : {};
  const current = from ? { ...base, [HISTORY_FIELD]: from } : { ...base };
  return [
    { ...current, [STEP_FIELD]: step },
    { ...base, [HISTORY_FIELD]: to, [STEP_FIELD]: step + 1 },
  ];
}

// The tab on screen after a change the server pushed (`workbench:persist`,
// `Tabs.to_storage/1`): the selected one, or null for the page while the
// Workbench is minimised or empty.
export function shownKey(payload) {
  if (!payload || payload.minimised) return null;
  return typeof payload.selected === "string" && payload.selected !== "" ? payload.selected : null;
}

// The current entry's state marked with what is on screen now, `key` or no
// tab for the page, its step and LiveView's state kept: an entry tells what
// was shown when the user left it, so Back to a page whose Workbench was
// minimised there shows the page, and a tab restored there comes back.
export function markShown(state, key) {
  const { [HISTORY_FIELD]: _tab, ...base } = state && typeof state === "object" ? state : {};
  return key ? { ...base, [HISTORY_FIELD]: key } : base;
}

// Which way a popstate went, from the step of the entry left (`last`) to
// the one reached: "back", "forward", or null when either is not the
// Workbench's.
export function historyDirection(last, reached) {
  if (last === null || reached === null || last === reached) return null;
  return reached < last ? "back" : "forward";
}
