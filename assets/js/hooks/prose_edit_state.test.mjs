// Tests for the plain parts of text edited in place (prose_edit_state.js).
// No test runner in assets/: run with Node's own,
// `node --test assets/js/hooks/prose_edit_state.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { changedOutside, inlinePayload, normalizeProse, startsEditing, popoverPlace } from "./prose_edit_state.js";

test("the payload is the field and value, with every data-value-* beside them", () => {
  const dataset = { field: "answer:why", valueId: "7", valueKind: "note", markdown: "old", value: "x" };
  assert.deepEqual(inlinePayload(dataset, "new"), { field: "answer:why", value: "new", id: "7", kind: "note" });
});

test("a saved text loses blank lines before and space after, and keeps its indent and breaks", () => {
  assert.equal(normalizeProse("\n\n  \n    code\nnext\n\n  "), "    code\nnext");
  assert.equal(normalizeProse("a\r\nb"), "a\nb");
  assert.equal(normalizeProse("   \n\t"), "");
  assert.equal(normalizeProse(null), "");
});

test("a click starts the editing unless it is on a link or ends a selection", () => {
  assert.equal(startsEditing({ onLink: false, selectedText: "" }), true);
  assert.equal(startsEditing({ onLink: true, selectedText: "" }), false);
  assert.equal(startsEditing({ onLink: false, selectedText: "copied" }), false);
});

test("the link popover sits under the caret and inside the editor", () => {
  const box = { top: 100, left: 50, width: 600 };
  assert.deepEqual(popoverPlace({ bottom: 160, left: 200 }, box, 330), { top: 66, left: 138 });
  assert.deepEqual(popoverPlace({ bottom: 160, left: 640 }, box, 330), { top: 66, left: 262 });
  assert.deepEqual(popoverPlace({ bottom: 160, left: 40 }, box, 330), { top: 66, left: 8 });
  assert.deepEqual(popoverPlace(null, box, 330), { top: 48, left: 12 });
});

test("a text someone else saved during the editing is told from the same text drawn again", () => {
  assert.equal(changedOutside("the plan", "the plan\n"), false);
  assert.equal(changedOutside("the plan", "another plan"), true);
  assert.equal(changedOutside("", null), false);
});
