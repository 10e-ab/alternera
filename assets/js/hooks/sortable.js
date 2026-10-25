// Drag-and-drop reordering hooks, all built on SortableJS by makeSortable.
//
// makeSortable(build, {rebuildOnUpdate}) returns a hook whose mounted()
// creates a Sortable on the hook's element with the options build(hook)
// returns, over the shared defaults (animation 150, ghostClass
// 'opacity-50'). build runs at every (re)creation, so an option read from
// the DOM (SortableNodes' read-only flag) follows the latest render. With
// rebuildOnUpdate (the default) updated() destroys and recreates the
// Sortable, so it sees the items LiveView patched in; destroyed() always
// destroys it. Each hook's onEnd decides whether anything moved and what to
// push: the event names and payloads are the server's contract.

import Sortable from "sortablejs";

export function makeSortable(build, { rebuildOnUpdate = true } = {}) {
  const hook = {
    mounted() {
      this._initSortable();
    },
    destroyed() {
      if (this._sortable) this._sortable.destroy();
    },
    _initSortable() {
      if (this._sortable) this._sortable.destroy();
      this._sortable = new Sortable(this.el, {
        animation: 150,
        ghostClass: "opacity-50",
        ...build(this),
      });
    },
  };

  if (rebuildOnUpdate) {
    hook.updated = function () {
      this._initSortable();
    };
  }

  return hook;
}

// Scenario steps (Tests > Scenarios editor). Created once: the list is
// re-rendered whole when the steps change.
export const SortableSteps = makeSortable(
  (hook) => ({
    delay: 100,
    handle: ".step-drag-handle",
    draggable: ".step-row",
    dragClass: "opacity-75",
    forceFallback: true,
    onEnd(evt) {
      if (evt.oldIndex !== evt.newIndex) {
        hook.pushEvent("reorder_step", {
          from_index: evt.oldIndex,
          to_index: evt.newIndex,
        });
      }
    },
  }),
  { rebuildOnUpdate: false },
);

// Group-by keys (Search, Pipelines, Tests).
export const SortableGroupBy = makeSortable((hook) => ({
  handle: ".drag-handle",
  draggable: ".group-key-pill",
  onEnd(evt) {
    if (evt.oldIndex !== evt.newIndex) {
      hook.pushEvent("reorder_group_keys", {
        from: evt.oldIndex,
        to: evt.newIndex,
      });
    }
  },
}));

// The Search page's Columns dialog: drag the shown columns into order, and
// slide a row to its new place when it moves (a column just added flashes).
// The pushed list is the shown keys in their new DOM order. The dragged row
// is moved back before the push, so the DOM stays LiveView's: the server's
// re-render puts it where it was dropped.
const sortableColumns = makeSortable((hook) => ({
  handle: ".drag-handle",
  draggable: ".table-layout-column",
  onStart(evt) {
    hook._nextSibling = evt.item.nextSibling;
  },
  onEnd(evt) {
    if (evt.oldIndex === evt.newIndex) return;
    const keys = Array.from(hook.el.querySelectorAll(".table-layout-column"))
      .filter((el) => el.dataset.shown === "true")
      .map((el) => el.dataset.key);
    // Put the row back where LiveView rendered it: the list stays
    // LiveView's to patch, and the server re-renders it in the new order.
    hook.el.insertBefore(evt.item, hook._nextSibling);
    hook.pushEvent("reorder_table_columns", { keys: keys });
  },
}));

export const SortableColumns = {
  ...sortableColumns,
  // A shown row that changes place slides there (FLIP): its position before
  // the patch is taken here, and updated() starts it from there. A row just
  // added is scrolled into view and highlighted instead.
  beforeUpdate() {
    this._before = new Map();
    this.el.querySelectorAll(".table-layout-column").forEach((row) => {
      this._before.set(row.id, row.getBoundingClientRect().top);
    });
  },
  updated() {
    this._initSortable();
    const before = this._before || new Map();
    const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    // A column just added: brought into view at once, then a short
    // highlight, so nothing else moves while the eye finds it.
    const added = [...this.el.querySelectorAll(".table-layout-column")].find((row) => !before.has(row.id));
    if (added) {
      added.scrollIntoView({ block: "nearest" });
      if (!reduce) {
        added.animate([{ backgroundColor: "rgba(59, 130, 246, 0.18)" }, { backgroundColor: "transparent" }], {
          duration: 900,
          easing: "ease-out",
        });
      }
      return;
    }
    // Rows that moved (reordered, or closing the gap of one removed) slide
    // from where they were.
    if (reduce) return;
    this.el.querySelectorAll(".table-layout-column").forEach((row) => {
      const dy = before.get(row.id) - row.getBoundingClientRect().top;
      if (Math.abs(dy) < 1) return;
      row.animate([{ transform: `translateY(${dy}px)` }, { transform: "none" }], { duration: 200, easing: "ease" });
    });
  },
};

// Conditions of the advanced search, within a group and across groups.
export const SortableConditions = makeSortable((hook) => ({
  group: "conditions", // Enable cross-group dragging
  delay: 0,
  delayOnTouchOnly: true,
  draggable: ".condition-row", // Only these elements are draggable
  filter: "input, select, button, label, .no-drag", // Don't start drag from interactive elements
  preventOnFilter: false, // Allow native events (click, input) on filtered elements
  dragClass: "opacity-75", // Class for the item being dragged
  forceFallback: true,
  onEnd(evt) {
    const fromPath = evt.from.dataset.groupPath;
    const toPath = evt.to.dataset.groupPath;

    if (fromPath !== toPath) {
      // Cross-group move
      hook.pushEvent("move_condition", {
        from_path: fromPath,
        to_path: toPath,
        from_index: evt.oldIndex,
        to_index: evt.newIndex,
      });
    } else if (evt.oldIndex !== evt.newIndex) {
      // Same group reorder
      hook.pushEvent("reorder_condition", {
        path: fromPath,
        from_index: evt.oldIndex,
        to_index: evt.newIndex,
      });
    }
  },
}));

// Pipeline editor node lists (PipelinesLive.Editor): every list of a
// section, a choice's branches and otherwise, a try and its catches is one
// Sortable in a shared group, so a node drags by its handle to any place of
// any list. The drop is the server's: the hook puts the DOM back where it
// was and pushes `drop_node` (the node's key, the target list's key, the
// index there) to the editor component that rendered the list, which moves
// the node in its tree and re-renders. Off when the editor is read only.
export const SortableNodes = makeSortable((hook) => ({
  group: "pipeline-nodes",
  draggable: "[data-node-item]",
  handle: ".node-drag-handle",
  fallbackOnBody: true,
  swapThreshold: 0.65,
  dragClass: "opacity-75",
  forceFallback: true,
  disabled: hook.el.dataset.readOnly === "true",
  onEnd(evt) {
    const item = evt.item;
    const from = evt.from;
    const to = evt.to;
    const key = item.dataset.nodeKey;
    const list = to.dataset.nodeList;
    const index = evt.newIndex;

    if (from === to && evt.oldIndex === evt.newIndex) {
      return;
    }

    // Undo Sortable's move: LiveView patches the lists from the tree.
    // Taken out first, so the old index counts the list without it.
    item.remove();
    from.insertBefore(item, from.children[evt.oldIndex] || null);

    if (key && list) {
      hook.pushEventTo(hook.el, "drop_node", { key: key, list: list, index: index });
    }
  },
}));
