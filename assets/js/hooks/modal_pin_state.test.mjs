// Tests for where a pinned modal's corner stays. No test runner in assets/:
// run with Node's own, `node --test assets/js/hooks/modal_pin_state.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as P from "./modal_pin_state.js";

test("a top is a rounded, non-negative number of pixels", () => {
  assert.equal(P.normalizeTop(312.4), 312);
  assert.equal(P.normalizeTop(0), 0);
  assert.equal(P.normalizeTop(-1), null);
  assert.equal(P.normalizeTop(Number.NaN), null);
  assert.equal(P.normalizeTop(Infinity), null);
  assert.equal(P.normalizeTop("300"), null);
  assert.equal(P.normalizeTop(null), null);
  assert.equal(P.normalizeTop(undefined), null);
});

test("a modal that is not pinned has no top", () => {
  assert.equal(P.resolveTop(false, 300, 200, 100), null);
});

test("a pinned modal keeps its top, else takes the one it had before, else now", () => {
  // Already pinned: switches and closes keep the corner.
  assert.equal(P.resolveTop(true, 300, 200, 100), 300);
  // The render that pins: where the lone modal was centred.
  assert.equal(P.resolveTop(true, null, 200.2, 32), 200);
  // Pinned on its first render (a reload with nothing kept): where it is.
  assert.equal(P.resolveTop(true, null, null, 150), 150);
  // Nothing measurable (a phone, minimised): none yet.
  assert.equal(P.resolveTop(true, null, null, null), null);
});

test("what goes on <html>", () => {
  assert.deepEqual(P.htmlPin(312.4), { attr: "true", property: "312px" });
  assert.equal(P.htmlPin(null), null);
  assert.equal(P.htmlPin(Number.NaN), null);
});

test("an editor among the tabs puts the pinned frame at the top of the window", () => {
  assert.equal(P.resolveTop(true, 300, 200, 100, true), P.TOP_GUTTER);
  assert.equal(P.resolveTop(true, null, 297, null, true), 0);
  assert.deepEqual(P.htmlPin(0), { attr: "true", property: "0px" });
  assert.equal(P.resolveTop(false, 300, 200, 100, true), null);
});
