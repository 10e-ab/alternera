// Tests for the Workbench's browser-side logic. No test runner in assets/:
// run with Node's own, `node --test assets/js/hooks/workbench_state.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as S from "./workbench_state.js";

const payload = {
  items: [
    { key: "trace:a", tenant_id: "t1", pane: 0 },
    { key: "trace:b", tenant_id: "t1", pane: 0 },
  ],
  selected: "trace:b",
  minimised: true,
  pinned: true,
  layout: 0,
  split: null,
  focused: 0,
  pane_selected: ["trace:b"],
};

test("a stored copy comes back for the same user", () => {
  const raw = JSON.stringify(S.toStored("u1", payload));
  assert.deepEqual(S.fromStored(raw, "u1"), {
    ...payload,
    workbench: null,
    scratch: null,
    ratio: null,
  });
});

test("another user's copy is ignored", () => {
  const raw = JSON.stringify(S.toStored("u1", payload));
  assert.equal(S.fromStored(raw, "u2"), null);
});

test("nothing, junk and an empty list read as none", () => {
  assert.equal(S.fromStored(null, "u1"), null);
  assert.equal(S.fromStored("{not json", "u1"), null);
  assert.equal(S.fromStored(JSON.stringify(S.toStored("u1", { items: [] })), "u1"), null);
});

test("the named Workbench and Scratch's tabs come back with the copy", () => {
  const raw = JSON.stringify(
    S.toStored("u1", {
      ...payload,
      workbench: { id: "w1", name: "erp" },
      scratch: { ...payload, items: [{ key: "trace:s", tenant_id: "t1", pane: 0 }] },
    }),
  );
  const read = S.fromStored(raw, "u1");
  assert.deepEqual(read.workbench, { id: "w1", name: "erp" });
  assert.deepEqual(read.scratch.items, [{ key: "trace:s", tenant_id: "t1", pane: 0 }]);
  assert.equal(read.scratch.user, undefined);
});

test("a named Workbench with no tab, or Scratch kept beside it, still reads", () => {
  const named = S.toStored("u1", { items: [], workbench: { id: "w1", name: "erp" } });
  assert.deepEqual(S.fromStored(JSON.stringify(named), "u1").workbench, { id: "w1", name: "erp" });

  const scratch = S.toStored("u1", { items: [], scratch: payload });
  assert.equal(S.fromStored(JSON.stringify(scratch), "u1").scratch.items.length, 2);
});

test("a malformed Workbench or an empty Scratch reads as none", () => {
  const stored = S.toStored("u1", {
    ...payload,
    workbench: { id: "", name: "x" },
    scratch: { items: [] },
  });
  assert.equal(stored.workbench, null);
  assert.equal(stored.scratch, null);
  assert.equal(S.toStored("u1", { ...payload, workbench: { id: 3 } }).workbench, null);
});

test("malformed items are dropped", () => {
  const stored = S.toStored("u1", {
    items: [{ key: "trace:a", tenant_id: 3 }, { key: "" }, null, { tenant_id: "t" }],
    selected: 5,
  });
  assert.deepEqual(stored.items, [{ key: "trace:a", tenant_id: null, pane: 0 }]);
  assert.equal(stored.selected, null);
  assert.equal(stored.minimised, false);
});

// A stand-in for a DOM element: `closest` answers for the selectors used.
const el = (matches) => ({
  closest: (selector) => (selector in matches ? matches[selector] : null),
});

test("a marked link or button names its item", () => {
  const opener = { getAttribute: () => "trace:x" };
  const sel = "a[data-workbench-open], button[data-workbench-open]";
  assert.equal(S.itemToOpen(el({ [sel]: opener })), "trace:x");
  assert.equal(S.itemToOpen(el({})), null);
  assert.equal(S.itemToOpen(null), null);
});

test("a live link is told apart from anything else", () => {
  assert.equal(S.followsLiveLink(el({ "a[data-phx-link]": {} })), true);
  assert.equal(S.followsLiveLink(el({})), false);
});

test("a stored copy without the pinned flag reads as not pinned", () => {
  const { pinned: _pinned, ...older } = payload;
  const raw = JSON.stringify({ user: "u1", ...older });
  assert.equal(S.fromStored(raw, "u1").pinned, false);
});

test("the pinned frame's top comes back for the same user only", () => {
  const raw = JSON.stringify(S.pinToStored("u1", 312.4));
  assert.equal(S.pinFromStored(raw, "u1"), 312);
  assert.equal(S.pinFromStored(raw, "u2"), null);
  assert.equal(S.pinFromStored(null, "u1"), null);
  assert.equal(S.pinFromStored("{not json", "u1"), null);
  assert.equal(S.pinFromStored(JSON.stringify({ user: "u1", top: "x" }), "u1"), null);
});

test("only a plain click is the Workbench's; a modified one is the browser's", () => {
  assert.equal(S.plainClick({ button: 0 }), true);
  assert.equal(S.plainClick({ button: 0, metaKey: true }), false);
  assert.equal(S.plainClick({ button: 0, ctrlKey: true }), false);
  assert.equal(S.plainClick({ button: 0, shiftKey: true }), false);
  assert.equal(S.plainClick({ button: 0, altKey: true }), false);
  assert.equal(S.plainClick({ button: 1 }), false);
  assert.equal(S.plainClick(null), false);
});

test("the tenant switcher asks only when its click leaves the unsaved tabs' tenant", () => {
  const link = { dataset: { tenantSwitch: "b" } };
  assert.equal(S.asksTenantSwitch({ button: 0 }, link, "a"), true);
  assert.equal(S.asksTenantSwitch({ button: 0 }, link, "b"), false);
  assert.equal(S.asksTenantSwitch({ button: 0, metaKey: true }, link, "a"), false);
  assert.equal(S.asksTenantSwitch({ button: 0 }, link, undefined), false);
  assert.equal(S.asksTenantSwitch({ button: 0 }, null, "a"), false);
});

test("scroll areas are kept per tab and found again by their path", () => {
  const leaf = { children: [], parentElement: null };
  const mid = { children: [{}, leaf], parentElement: null };
  const root = { children: [mid], parentElement: null };
  leaf.parentElement = mid;
  mid.parentElement = root;
  assert.equal(S.scrollPath(root, leaf), "0.1");
  assert.equal(S.followPath(root, "0.1"), leaf);
  assert.equal(S.followPath(root, "3"), null);
  assert.equal(S.scrollPath(root, { parentElement: null }), null);

  let m = S.rememberScroll({}, "pipeline:p1", "0.1", 1200, 0);
  m = S.rememberScroll(m, "trace:t1", "0", 40, 0);
  assert.deepEqual(m["pipeline:p1"], { "0.1": { top: 1200, left: 0 } });
  m = S.rememberScroll(m, "pipeline:p1", "0.1", 0, 0);
  assert.deepEqual(m["pipeline:p1"], {});
  assert.deepEqual(Object.keys(S.forgetClosed(m, ["trace:t1"])), ["trace:t1"]);
});

test("nested panes come back: each tab's pane, the layout, the focus and the selections", () => {
  const layout = {
    split: "right",
    ratio: 0.3,
    children: [0, { split: "down", ratio: 0.5, children: [1, 2] }],
  };
  const split = {
    items: [
      { key: "test:a", tenant_id: "t1", pane: 0 },
      { key: "pipeline:b", tenant_id: "t1", pane: 1 },
      { key: "trace:c", tenant_id: "t1", pane: 2 },
    ],
    selected: "trace:c",
    minimised: false,
    pinned: true,
    layout,
    split: "right",
    focused: 2,
    pane_selected: ["test:a", "pipeline:b", "trace:c"],
  };
  const raw = JSON.stringify(S.toStored("u1", split));
  assert.deepEqual(S.fromStored(raw, "u1"), {
    ...split,
    workbench: null,
    scratch: null,
    ratio: null,
  });
});

test("a copy of the two-pane days keeps its split and its ratio for the server", () => {
  const older = {
    user: "u1",
    items: [
      { key: "test:a", tenant_id: "t1", pane: 0 },
      { key: "pipeline:b", tenant_id: "t1", pane: 1 },
    ],
    selected: "pipeline:b",
    split: "down",
    focused: 1,
    pane_selected: ["test:a", "pipeline:b"],
    ratio: 0.3,
  };
  const read = S.fromStored(JSON.stringify(older), "u1");
  assert.equal(read.layout, null);
  assert.equal(read.split, "down");
  assert.equal(read.ratio, 0.3);
  assert.deepEqual(
    read.items.map((item) => item.pane),
    [0, 1],
  );
});

test("an unknown split, focus or pane reads as one pane, the first", () => {
  const stored = S.toStored("u1", {
    items: [{ key: "trace:a", tenant_id: "t", pane: 7 }],
    split: "diagonal",
    focused: 9,
    pane_selected: "trace:a",
  });
  assert.equal(stored.split, null);
  assert.equal(stored.focused, 0);
  assert.deepEqual(stored.pane_selected, []);
  assert.equal(stored.items[0].pane, 0);
  assert.equal(stored.layout, null);
});

test("a layout that is no tree of at most four distinct panes reads as none", () => {
  const node = (a, b, split = "right") => ({ split, ratio: 0.5, children: [a, b] });
  assert.deepEqual(S.normalizeLayout(2), 2);
  assert.deepEqual(S.normalizeLayout(node(0, node(1, 2, "down"))), node(0, node(1, 2, "down")));
  assert.equal(S.normalizeLayout(node(0, 0)), null);
  assert.equal(S.normalizeLayout(node(0, 4)), null);
  assert.equal(S.normalizeLayout({ split: "diagonal", children: [0, 1] }), null);
  assert.equal(S.normalizeLayout({ split: "right", children: [0] }), null);
  assert.deepEqual(S.normalizeLayout(node(node(node(0, 1), 2), 3)), node(node(node(0, 1), 2), 3));
  assert.equal(S.normalizeLayout(node(node(node(node(0, 1), 2), 3), 4)), null);
  assert.equal(S.normalizeLayout(null), null);
  assert.equal(S.normalizeLayout("0"), null);
  assert.deepEqual(S.normalizeLayout({ split: "down", ratio: 9, children: [1, 0] }), {
    split: "down",
    ratio: S.MAX_RATIO,
    children: [1, 0],
  });
  assert.deepEqual(S.normalizeLayout({ split: "down", children: [1, 0] }).ratio, S.DEFAULT_RATIO);
});

test("the divider's ratio is kept within its bounds", () => {
  assert.equal(S.normalizeRatio(0.5), 0.5);
  assert.equal(S.normalizeRatio(0.01), S.MIN_RATIO);
  assert.equal(S.normalizeRatio(2), S.MAX_RATIO);
  assert.equal(S.normalizeRatio("0.4"), null);
  assert.equal(S.normalizeRatio(NaN), null);
});

test("the pointer gives the ratio across for right and down for down", () => {
  const rect = { left: 100, top: 50, width: 1000, height: 400 };
  assert.equal(S.ratioAt(rect, { x: 400, y: 0 }, "right"), 0.3);
  assert.equal(S.ratioAt(rect, { x: 0, y: 250 }, "down"), 0.5);
  assert.equal(S.ratioAt(rect, { x: 1090, y: 0 }, "right"), S.MAX_RATIO);
});

test("a drop lands between the tabs it falls between, rows wrapping", () => {
  // Two rows: a b c on the first (y 0-20), d e on the second (y 24-44).
  const box = (left, top) => ({ left, right: left + 100, top, bottom: top + 20 });
  const rects = [box(0, 0), box(110, 0), box(220, 0), box(0, 24), box(110, 24)];
  assert.equal(S.dropIndex(rects, { x: 10, y: 10 }), 0);
  assert.equal(S.dropIndex(rects, { x: 70, y: 10 }), 1);
  assert.equal(S.dropIndex(rects, { x: 400, y: 10 }), 3);
  assert.equal(S.dropIndex(rects, { x: 20, y: 30 }), 3);
  assert.equal(S.dropIndex(rects, { x: 400, y: 30 }), 5);
  assert.equal(S.dropIndex(rects, { x: 0, y: 60 }), 5);
  assert.equal(S.dropIndex([], { x: 0, y: 0 }), 0);
});

test("a move between tabs marks the current entry and copies LiveView's state", () => {
  const lv = { type: "patch", id: "phx-1", position: 3, scroll: 120 };
  const [current, next] = S.historyEntries(lv, "trace:a", "trace:b", 7);

  assert.deepEqual(current, { ...lv, [S.HISTORY_FIELD]: "trace:a", [S.STEP_FIELD]: 7 });
  assert.deepEqual(next, { ...lv, [S.HISTORY_FIELD]: "trace:b", [S.STEP_FIELD]: 8 });
  assert.deepEqual(lv, { type: "patch", id: "phx-1", position: 3, scroll: 120 });
});

test("a move from an entry without state starts from an empty one", () => {
  const [current, next] = S.historyEntries(null, "trace:a", "trace:b", 1);
  assert.deepEqual(current, { [S.HISTORY_FIELD]: "trace:a", [S.STEP_FIELD]: 1 });
  assert.deepEqual(next, { [S.HISTORY_FIELD]: "trace:b", [S.STEP_FIELD]: 2 });
});

test("a move from the page leaves no tab on the current entry", () => {
  const marked = { type: "patch", [S.HISTORY_FIELD]: "trace:a", [S.STEP_FIELD]: 3 };
  const [current, next] = S.historyEntries(marked, null, "trace:b", 9);

  assert.deepEqual(current, { type: "patch", [S.STEP_FIELD]: 9 });
  assert.equal(S.historyKey(current), null);
  assert.deepEqual(next, { type: "patch", [S.HISTORY_FIELD]: "trace:b", [S.STEP_FIELD]: 10 });
});

test("the entry on screen follows a minimise and a restore", () => {
  const lv = { type: "patch", id: "phx-1", [S.HISTORY_FIELD]: "trace:a", [S.STEP_FIELD]: 3 };

  assert.equal(S.shownKey({ selected: "trace:a", minimised: true }), null);
  assert.equal(S.shownKey({ selected: null, minimised: false }), null);
  assert.equal(S.shownKey({ selected: "trace:a", minimised: false }), "trace:a");

  const page = S.markShown(lv, null);
  assert.deepEqual(page, { type: "patch", id: "phx-1", [S.STEP_FIELD]: 3 });
  assert.equal(S.historyKey(page), null);

  assert.deepEqual(S.markShown(page, "trace:b"), { ...page, [S.HISTORY_FIELD]: "trace:b" });
  assert.deepEqual(S.markShown(null, "trace:b"), { [S.HISTORY_FIELD]: "trace:b" });
});

test("the steps of the entries left and reached give the direction", () => {
  assert.equal(S.historyStep({ [S.STEP_FIELD]: 4 }), 4);
  assert.equal(S.historyStep({ type: "patch" }), null);
  assert.equal(S.historyDirection(5, 4), "back");
  assert.equal(S.historyDirection(4, 5), "forward");
  assert.equal(S.historyDirection(null, 4), null);
  assert.equal(S.historyDirection(4, null), null);
  assert.equal(S.historyDirection(4, 4), null);
});

test("only an entry the Workbench marked names a tab", () => {
  assert.equal(S.historyKey({ [S.HISTORY_FIELD]: "trace:a", type: "patch" }), "trace:a");
  assert.equal(S.historyKey({ type: "patch", id: "phx-1" }), null);
  assert.equal(S.historyKey({ [S.HISTORY_FIELD]: "" }), null);
  assert.equal(S.historyKey({ [S.HISTORY_FIELD]: 3 }), null);
  assert.equal(S.historyKey(null), null);
});

test("forLoad: a load for a URL of its own minimises, a reload does not", () => {
  const stored = { items: [{ key: "trace:a" }], minimised: false };
  assert.equal(S.forLoad(stored, "navigate").minimised, true);
  assert.equal(S.forLoad(stored, "reload").minimised, false);
  assert.equal(S.forLoad(stored, "back_forward").minimised, false);
  assert.equal(S.forLoad(null, "navigate"), null);
});

test("No Workbench is the browser tab's own choice, else the user's last", () => {
  const own = (none) => JSON.stringify(S.toStored("u1", { items: [], none }));
  const last = (none) => JSON.stringify(S.lastChoice("u1", { none }));
  assert.equal(S.noneChosen(own(true), last(false), "u1"), true);
  assert.equal(S.noneChosen(own(false), last(true), "u1"), false);
  assert.equal(S.noneChosen(null, last(true), "u1"), true);
  assert.equal(S.noneChosen(null, null, "u1"), false);
  assert.equal(S.noneChosen("{not json", last(true), "u2"), false);
});

test("the page behind a new tab goes where the user came from, or to the list", () => {
  const at = "http://localhost/tests/1/edit";
  assert.equal(S.pageBehind(at, "http://localhost/search?q=a", "/tests"), "/search?q=a");
  assert.equal(S.pageBehind(at, null, "/tests"), "/tests");
  assert.equal(S.pageBehind(at, at + "?x=1", "/tests"), "/tests");
  assert.equal(S.pageBehind(at, null, null), null);
});

test("the page behind a new tab stays in the page's tenant", () => {
  const at = "http://localhost/tests/1/edit?tenant_id=b";
  assert.equal(S.pageBehind(at, "http://localhost/search", "/tests"), "/tests?tenant_id=b");
  assert.equal(
    S.pageBehind(at, "http://localhost/search?tenant_id=b", "/tests"),
    "/search?tenant_id=b",
  );
});

test("an address without a tenant is in the user's own", () => {
  const at = "http://localhost/tests/1/edit";
  const inB = at + "?tenant_id=b";
  assert.equal(S.pageBehind(inB, "http://localhost/search?q=a", "/tests", "b"), "/search?q=a");
  assert.equal(
    S.pageBehind(at, "http://localhost/search?tenant_id=b", "/tests", "b"),
    "/search?tenant_id=b",
  );
  assert.equal(
    S.pageBehind(inB, "http://localhost/search?q=a", "/tests", "c"),
    "/tests?tenant_id=b",
  );
});

test("the page behind is never one that makes something new", () => {
  const at = "http://localhost/pipelines/1/flow";
  for (const made of ["/pipelines/new/flow", "/tests/new?type=mock"]) {
    assert.equal(S.pageBehind(at, "http://localhost" + made, "/pipelines"), "/pipelines");
  }
  assert.equal(S.pageBehind(at, "http://localhost/search?q=new", "/pipelines"), "/search?q=new");
});
