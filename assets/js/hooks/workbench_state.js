// The Workbench's browser-side logic as plain functions: no DOM, no storage
// (`workbench.js`, the Workbench hook, does both). Tested on its own with
// `node --test assets/js/hooks/workbench_state.test.mjs`.
//
// The server holds the tabs (ReactiveProxyWeb.WorkbenchLive). The browser
// keeps only what a reload needs to ask for them again, in sessionStorage
// under STORAGE_KEY:
//
//   {
//     user:      the id of the user whose tabs these are,
//     items:     [{key, tenant_id}], in tab order,
//     selected:  the selected key | null,
//     minimised: whether the Workbench was minimised,
//     pinned:    whether its frame was pinned (a second tab had opened)
//   }
//
// and, under PIN_STORAGE_KEY, where the pinned frame's top edge is, which
// only the browser knows (the hook measures it): {user, top}.
//
// A copy written for another user (a sign-out and another sign-in in the
// same browser tab) is ignored.

import { normalizeTop } from "./modal_pin_state.js";

export const STORAGE_KEY = "rp-workbench";
export const PIN_STORAGE_KEY = "rp-workbench-pin";

// What the server pushes on every change (`Tabs.to_storage/1`), stamped
// with the user's id, as stored.
export function toStored(userId, payload) {
  return {
    user: String(userId),
    items: normalizeItems(payload && payload.items),
    selected: (payload && typeof payload.selected === "string" && payload.selected) || null,
    minimised: Boolean(payload && payload.minimised),
    pinned: Boolean(payload && payload.pinned),
  };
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
// takes it ({items, selected, minimised, pinned}); null when there is none, it is
// unreadable, empty or another user's.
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
  if (items.length === 0) return null;

  return {
    items,
    selected: typeof parsed.selected === "string" ? parsed.selected : null,
    minimised: parsed.minimised === true,
    pinned: parsed.pinned === true,
  };
}

function normalizeItems(items) {
  if (!Array.isArray(items)) return [];
  return items
    .filter((item) => item && typeof item.key === "string" && item.key !== "")
    .map((item) => ({
      key: item.key,
      tenant_id: typeof item.tenant_id === "string" ? item.tenant_id : null,
    }));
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

export function itemToOpen(el) {
  if (!el || typeof el.closest !== "function") return null;
  const opener = el.closest("a[data-workbench-open], button[data-workbench-open]");
  if (!opener) return null;
  const item = opener.getAttribute("data-workbench-open");
  return item ? item : null;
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
// to, or the Workbench restored) opens where it was left: the frame's body
// and the areas inside it (an editor's columns, a code editor). An area is
// named by its path of child indexes from the panel (`scrollPath`), which
// is the same for the same tab drawn again; `memory` is
// {tabKey: {path: {top, left}}}.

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
