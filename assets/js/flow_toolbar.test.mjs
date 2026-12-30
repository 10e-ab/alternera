// Tests for the canvas toolbar's corners. Run with Node's own runner:
// `node --test assets/js/flow_toolbar.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { CORNERS, clampDrag, nearestCorner, nextCorner, readCorner, writeCorner } from "./flow_toolbar.js";

const area = { left: 200, top: 50, width: 1000, height: 600 };
const at = (left, top) => ({ left, top, width: 300, height: 40 });

function storage(initial = {}) {
  const values = { ...initial };
  return {
    getItem: (key) => values[key] ?? null,
    setItem: (key, value) => (values[key] = value),
  };
}

test("let go in a quarter of the canvas, it lands in that corner", () => {
  assert.equal(nearestCorner(at(210, 60), area), "tl");
  assert.equal(nearestCorner(at(880, 60), area), "tr");
  assert.equal(nearestCorner(at(210, 600), area), "bl");
  assert.equal(nearestCorner(at(880, 600), area), "br");
});

test("the toolbar's centre decides, not its edge", () => {
  // Its left edge is in the left half, its centre (710) in the right.
  assert.equal(nearestCorner(at(560, 60), area), "tr");
  assert.equal(nearestCorner(at(540, 60), area), "tl");
});

test("a click goes round every corner and back", () => {
  let corner = "tr";
  const seen = CORNERS.map(() => (corner = nextCorner(corner)));
  assert.deepEqual(seen, ["br", "bl", "tl", "tr"]);
});

test("a drag keeps the toolbar inside the canvas", () => {
  const box = at(880, 60);
  assert.deepEqual(clampDrag(-100, 30, box, area), { x: -100, y: 30 });
  assert.deepEqual(clampDrag(500, -500, box, area), { x: 20, y: -10 });
  assert.deepEqual(clampDrag(-5000, 5000, box, area), { x: -680, y: 550 });
});

test("the corner is remembered; anything unknown is the first one", () => {
  const kept = storage();
  assert.equal(readCorner(kept), "tr");
  writeCorner(kept, "bl");
  assert.equal(readCorner(kept), "bl");
  assert.equal(readCorner(storage({ "pipeline-flow-toolbar-corner": "middle" })), "tr");
});

test("a browser that refuses storage still gets a corner", (t) => {
  t.mock.method(console, "warn", () => {});
  const refuses = {
    getItem: () => {
      throw new Error("denied");
    },
    setItem: () => {
      throw new Error("denied");
    },
  };
  assert.equal(readCorner(refuses), "tr");
  writeCorner(refuses, "bl");
  assert.equal(console.warn.mock.callCount(), 2);
});
