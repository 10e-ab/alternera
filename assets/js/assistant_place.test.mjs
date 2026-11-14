// Tests for the assistant's place in the browser: the chip's text and
// title, and the highlight's rectangle. No test runner in assets/: run with
// Node's own, `node --test assets/js/assistant_place.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { keptCrumbs, placeLabel, placeTitle } from "./assistant_place.js";
import { clipRect } from "./assistant_place_highlight.js";

const crumb = (t, p = false) => ({ t, p });

const place = {
  key: null,
  crumbs: [crumb("Flow · orders"), crumb("Configuration"), crumb("Script"), crumb("Full body")],
  field: crumb("Source"),
  ids: ["step:filters"],
};

test("no place, no label and no title", () => {
  assert.equal(placeLabel(null), "");
  assert.equal(placeTitle(null), "");
});

test("the label is the last three crumbs and the field, as the server writes it", () => {
  // PageContext.place_label/1 gives the same text for the same place.
  assert.equal(placeLabel(place), "Configuration › Script › Full body › Source");
});

test("the label names one line or a range", () => {
  assert.equal(placeLabel({ ...place, lines: { from: 4, to: 4 } }), "Configuration › Script › Full body › Source · line 4");
  assert.equal(placeLabel({ ...place, lines: { from: 3, to: 9 } }), "Configuration › Script › Full body › Source · lines 3–9");
});

test("a place without a field ends at its last crumb", () => {
  assert.equal(placeLabel({ ...place, field: null }), "Configuration › Script › Full body");
  assert.equal(placeLabel({ ...place, crumbs: place.crumbs.slice(0, 1), field: null }), "Flow · orders");
});

test("the title is the whole path, the field named as one", () => {
  assert.equal(placeTitle(place), "Flow · orders › Configuration › Script › Full body › field Source");
  assert.equal(placeTitle({ ...place, field: null }), "Flow · orders › Configuration › Script › Full body");
});

const viewport = { width: 1200, height: 800 };
const rect = (top, left, bottom, right) => ({ top, left, bottom, right });

test("the highlight is the element padded by three pixels", () => {
  assert.deepEqual(clipRect(rect(100, 200, 140, 500), { viewport }), { top: 97, left: 197, width: 306, height: 46 });
});

test("a scrolling ancestor cuts it to what shows", () => {
  const clips = [rect(120, 0, 800, 1200), rect(0, 250, 800, 1200)];
  assert.deepEqual(clipRect(rect(100, 200, 140, 500), { clips, viewport }), { top: 120, left: 250, width: 253, height: 23 });
});

test("it stays below the navbar and left of the assistant's panel", () => {
  assert.deepEqual(clipRect(rect(30, 600, 100, 1000), { top: 56, right: 752, viewport }), {
    top: 56,
    left: 597,
    width: 155,
    height: 47,
  });
});

test("it stays inside the viewport", () => {
  assert.deepEqual(clipRect(rect(-50, -50, 900, 1300), { viewport }), { top: 0, left: 0, width: 1200, height: 800 });
});

test("nothing shows of an element scrolled out of view or under the panel", () => {
  assert.equal(clipRect(rect(900, 0, 950, 100), { viewport }), null);
  assert.equal(clipRect(rect(100, 0, 140, 300), { clips: [rect(200, 0, 800, 1200)], viewport }), null);
  assert.equal(clipRect(rect(100, 800, 140, 1000), { right: 752, viewport }), null);
  // Less than four pixels is not a box.
  assert.equal(clipRect(rect(100, 0, 140, 300), { top: 140, viewport }), null);
});

test("a name is kept once, where it first stands, after the page's title", () => {
  const crumbs = [crumb("Pipelines"), crumb("Executions"), crumb("Pipelines"), crumb("Filters"), crumb("Filters")];
  assert.deepEqual(
    keptCrumbs(crumbs, "Pipelines").map((c) => c.t),
    ["Pipelines", "Executions", "Filters"],
  );
  assert.deepEqual(
    keptCrumbs([crumb("A"), crumb("B"), crumb("A")], null).map((c) => c.t),
    ["A", "B"],
  );
});
