// How the command palette turns the elements it found on the page into its
// list: which layer each entry is on (`layer/2`), and which entries of one
// label are the same entry twice and which are different entries that need
// telling apart (`dedupe/2`). Nothing here reads the document: an element is
// used only through `tagName`, `attributes`, `form` and `contains`, so
// `palette_entries.test.mjs` runs it with plain objects under `node --test`.

import { entrySuffixes } from "./palette_names.js";

// What an element does when picked, so that two entries of the same name
// and section can be told apart: a link's address, or a control's event and
// values. Null when nothing says (a control driven by a hook alone), so the
// element counts as its own.
const BEHAVIOUR_ATTRS = new Set(["phx-click", "phx-target", "href", "name", "value", "data-workbench-open"]);

export function behaviour(el) {
  if (el.tagName === "A") return `a:${hrefOf(el)}`;
  const parts = [];
  for (const attr of el.attributes) {
    const n = attr.name;
    if (BEHAVIOUR_ATTRS.has(n) || n.startsWith("phx-value-") || n.startsWith("data-flow-")) {
      parts.push(`${n}=${attr.value}`);
    }
  }
  if (el.form && el.form.id) parts.push(`form=${el.form.id}`);
  if (parts.length === 0) return null;
  return `${el.tagName}:${parts.sort().join("&")}`;
}

function hrefOf(el) {
  const attr = [...el.attributes].find((a) => a.name === "href");
  return attr ? attr.value : null;
}

// Which layer each entry is on, and which entries stay: a popover (a dialog
// that is not modal, such as the Workbench switcher) is 2, the topmost modal
// (a page's dialog, the Workbench) 1, the page 0. While a modal is open the
// page under it is left out, as it cannot be clicked, but for what sits in
// a `data-palette-global` element (`isGlobal`). The entries come back on top
// first, otherwise in the order given (a stable sort), each with `rank` and
// `modal` (on a dialog).
export function layer(items, { top, popovers }, isGlobal) {
  const rankOf = (el) => {
    if (popovers.some((p) => p.contains(el))) return 2;
    return top && top.contains(el) ? 1 : 0;
  };
  return items
    .map((item) => {
      const rank = rankOf(item.el);
      return { ...item, rank, modal: rank > 0 };
    })
    .filter((item) => !top || item.rank > 0 || isGlobal(item.el))
    .sort((a, b) => b.rank - a.rank);
}

// One entry per (label, section, sort: field, checkbox or action). Entries
// of the same name that do the same thing (a step's "Go to" chips, a copy
// of a button for another screen width) collapse into the first, which is
// an open dialog's (`layer/2` put them first), then the first in the
// document. Entries of the same name that do different things (each row's
// "Remove header") all stay, told apart by the names around them
// (`qualifiers(el)`, innermost first; `entrySuffixes/1`), or numbered when
// those do not tell them apart: dropping all but one left the rest out of
// reach.
export function dedupe(items, qualifiers) {
  const groups = new Map();
  // A field and a control of the same name (the Cron field and the Cron
  // mode beside it, a section's nav button and its field) are told apart by
  // their icon and type: they are not the same entry twice.
  const sort = (item) => (item.kind === "field" || item.kind === "checkbox" ? item.kind : "action");
  for (const item of items) {
    const key = `${item.label.toLowerCase().trim()}|${item.section ?? ""}|${sort(item)}`;
    if (!groups.has(key)) groups.set(key, []);
    const group = groups.get(key);
    const does = behaviour(item.el);
    if (does !== null && group.some((other) => other.does === does)) continue;
    group.push({ item, does });
  }

  const relabelled = new Map();
  for (const group of groups.values()) {
    if (group.length < 2) continue;
    const suffixes = entrySuffixes(group.map(({ item }) => qualifiers(item.el)));
    group.forEach(({ item }, i) => {
      if (suffixes[i]) relabelled.set(item, item.label + suffixes[i]);
    });
  }

  const kept = new Set([...groups.values()].flat().map(({ item }) => item));
  return items
    .filter((item) => kept.has(item))
    .map((item) => (relabelled.has(item) ? { ...item, label: relabelled.get(item) } : item));
}
