// Tests for the editor's find (find.js). Run with Node's own runner:
// `node --test assets/js/lua_editor/find.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { EditorState } from "@codemirror/state";
import { findMatches, clampIndex, findExtension, findField, setFindEffect } from "./find.js";

test("every case-insensitive match, in order, none overlapping", () => {
  assert.deepEqual(findMatches("Path: /a\npath: /b", "path"), [[0, 4], [9, 13]]);
  assert.deepEqual(findMatches("aaaa", "aa"), [[0, 2], [2, 4]]);
  assert.deepEqual(findMatches("abc", "x"), []);
  assert.deepEqual(findMatches("abc", ""), []);
});

test("the current match stays within the list", () => {
  assert.equal(clampIndex(5, 3), 2);
  assert.equal(clampIndex(-1, 3), 0);
  assert.equal(clampIndex(4, 0), 0);
});

test("a character whose lower case has another length leaves the offsets alone", () => {
  // "İ" lowers to two code units; a match after it is still where it is.
  const text = "İstanbul path";
  assert.deepEqual(findMatches(text, "PATH"), [[9, 13]]);
  assert.equal(text.slice(9, 13), "path");
});

test("an edit looks again at the lines it touched, the others moved along", () => {
  let state = EditorState.create({ doc: "path a\nnone\npath b", extensions: findExtension(null) });
  state = state.update({ effects: setFindEffect.of({ term: "path", index: 1 }) }).state;
  assert.deepEqual(state.field(findField).matches, [[0, 4], [12, 16]]);

  // A line above gains a match; the last one moves down.
  state = state.update({ changes: { from: 7, to: 11, insert: "a path" } }).state;
  const { matches, index } = state.field(findField);
  assert.deepEqual(matches, [[0, 4], [9, 13], [14, 18]]);
  assert.equal(state.doc.sliceString(14, 18), "path");
  assert.equal(index, 1);

  // A match cut through is gone.
  state = state.update({ changes: { from: 1, to: 2 } }).state;
  assert.deepEqual(state.field(findField).matches, [[8, 12], [13, 17]]);
});
