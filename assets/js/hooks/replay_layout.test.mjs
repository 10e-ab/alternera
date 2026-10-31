import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DEFAULT_COLLAPSED,
  DEFAULT_WEIGHTS,
  clampPercent,
  defaultLayout,
  draggedPercent,
  handlePair,
  movedWeights,
  normalizeLayout,
} from "./replay_layout.js";

test("a column keeps at least a quarter of the width", () => {
  assert.equal(clampPercent(10), 25);
  assert.equal(clampPercent(90), 75);
  assert.equal(clampPercent(40), 40);
});

test("a drag moves the divider by its share of the width", () => {
  assert.equal(draggedPercent({ from: 50, dx: 100, width: 1000 }), 60);
  assert.equal(draggedPercent({ from: 50, dx: -900, width: 1000 }), 25);
  assert.equal(draggedPercent({ from: 50, dx: 900, width: 1000 }), 75);
});

test("a grid with no width keeps the divider", () => {
  assert.equal(draggedPercent({ from: 40, dx: 100, width: 0 }), 40);
});

test("a drag moves weight between the two by pixels and keeps their sum", () => {
  assert.deepEqual(movedWeights({ weights: [2, 5], heights: [200, 500], dy: 100 }), [3, 4]);
});

test("neither section goes under the minimum", () => {
  const down = movedWeights({ weights: [1, 1], heights: [200, 200], dy: 1000, min: 100 });
  assert.deepEqual(down, [1.5, 0.5]);

  const up = movedWeights({ weights: [1, 1], heights: [200, 200], dy: -1000, min: 100 });
  assert.deepEqual(up, [0.5, 1.5]);
});

test("two sections too short for the minimum stay as they are", () => {
  assert.deepEqual(movedWeights({ weights: [2, 5], heights: [30, 30], dy: 10 }), [2, 5]);
});

test("a handle moves the two open sections on either side", () => {
  const names = (before, after, collapsed = {}) => handlePair(before, after, collapsed);

  assert.deepEqual(names(["headers"], ["body", "run"]), ["headers", "body"]);
  assert.deepEqual(names(["headers", "body"], ["run"]), ["body", "run"]);
});

test("a folded section between two open ones leaves one handle, for those two", () => {
  const collapsed = { body: true };

  assert.deepEqual(handlePair(["headers"], ["body", "run"], collapsed), ["headers", "run"]);
  assert.equal(handlePair(["headers", "body"], ["run"], collapsed), null);
});

test("no handle beside a folded section with no open neighbour", () => {
  const collapsed = { body: true, run: true };

  assert.equal(handlePair(["headers"], ["body", "run"], collapsed), null);
  assert.equal(handlePair(["headers", "body"], ["run"], collapsed), null);
});

test("no handle before the first section or after the last", () => {
  assert.equal(handlePair([], ["body", "run"], {}), null);
  assert.equal(handlePair(["headers", "body"], [], {}), null);
});

test("nothing stored is the default layout", () => {
  assert.deepEqual(normalizeLayout(null), defaultLayout());
  assert.deepEqual(normalizeLayout("junk"), defaultLayout());
});

test("a stored layout comes back", () => {
  const stored = {
    requestPercent: 40,
    weights: { headers: 1, body: 7, run: 3 },
    collapsed: { body: true, run: false },
  };

  assert.deepEqual(normalizeLayout(stored), stored);
});

test("the run starts folded, Headers and Body open", () => {
  assert.deepEqual(defaultLayout().collapsed, { run: true });
  assert.deepEqual(normalizeLayout({ collapsed: { body: true } }).collapsed, {
    run: true,
    body: true,
  });
});

test("opening the run is remembered", () => {
  assert.equal(normalizeLayout({ collapsed: { run: false } }).collapsed.run, false);
});

test("what makes no sense in storage falls back, field by field", () => {
  const layout = normalizeLayout({
    requestPercent: 3,
    weights: { headers: -1, body: "x", run: 4, other: 9 },
    collapsed: { headers: "yes", other: true },
  });

  assert.equal(layout.requestPercent, 25);
  assert.deepEqual(layout.weights, { ...DEFAULT_WEIGHTS, run: 4 });
  assert.deepEqual(layout.collapsed, DEFAULT_COLLAPSED);
});

test("the default layout does not share its weights", () => {
  defaultLayout().weights.body = 1;

  assert.equal(defaultLayout().weights.body, DEFAULT_WEIGHTS.body);
});
