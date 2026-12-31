// Tests for the room of the details beside the canvas. Run with Node's own
// runner: `node --test assets/js/flow_details.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { detailsRoom, foldedAfter, visibleRight } from "./flow_details.js";

test("the details narrow, then lie over the canvas, as the flow narrows", () => {
  assert.equal(detailsRoom(1448), "wide");
  assert.equal(detailsRoom(1025), "wide");
  assert.equal(detailsRoom(1024), "narrow");
  assert.equal(detailsRoom(897), "narrow");
  assert.equal(detailsRoom(896), "over");
  assert.equal(detailsRoom(520), "over");
});

test("a new pick opens them, and no pick folds them", () => {
  assert.equal(foldedAfter(null, "before/0", true), false);
  assert.equal(foldedAfter("before/0", "after/1", true), false);
  assert.equal(foldedAfter("before/0", null, false), true);
});

test("with the same pick they stay as the user left them", () => {
  assert.equal(foldedAfter("before/0", "before/0", true), true);
  assert.equal(foldedAfter("before/0", "before/0", false), false);
  assert.equal(foldedAfter(null, null, false), false);
});

test("a step is brought left of details that cover the canvas", () => {
  const view = { left: 100, right: 900 };
  assert.equal(visibleRight(view, { width: 200 }, null), 900);
  assert.equal(visibleRight(view, { width: 200 }, { left: 900 }), 900);
  assert.equal(visibleRight(view, { width: 200 }, { left: 500 }), 500);
  assert.equal(visibleRight(view, { width: 200 }, { left: 250 }), 900);
});
