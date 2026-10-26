// Tests for the Workbench's browser-side logic. No test runner in assets/:
// run with Node's own, `node --test assets/js/hooks/workbench_state.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as S from "./workbench_state.js";

const payload = {
  items: [
    { key: "trace:a", tenant_id: "t1" },
    { key: "trace:b", tenant_id: "t1" },
  ],
  selected: "trace:b",
  minimised: true,
  pinned: true,
};

test("a stored copy comes back for the same user", () => {
  const raw = JSON.stringify(S.toStored("u1", payload));
  assert.deepEqual(S.fromStored(raw, "u1"), payload);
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

test("malformed items are dropped", () => {
  const stored = S.toStored("u1", {
    items: [{ key: "trace:a", tenant_id: 3 }, { key: "" }, null, { tenant_id: "t" }],
    selected: 5,
  });
  assert.deepEqual(stored.items, [{ key: "trace:a", tenant_id: null }]);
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
