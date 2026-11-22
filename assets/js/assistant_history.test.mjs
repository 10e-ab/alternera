// Tests for the assistant message box's Up/Down history. No test runner in
// assets/: run with Node's own, `node --test assets/js/assistant_history.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createHistory, onFirstLine, onLastLine } from "./assistant_history.js";

const loaded = (entries) => {
  const history = createHistory();
  history.load(entries);
  return history;
};

test("Up walks back from the newest, and stops at the oldest", () => {
  const history = loaded(["third", "second", "first"]);
  assert.equal(history.older("typing"), "third");
  assert.equal(history.older("third"), "second");
  assert.equal(history.older("second"), "first");
  assert.equal(history.older("first"), null);
});

test("Down walks forward and puts back what was typed past the newest", () => {
  const history = loaded(["second", "first"]);
  history.older("half a thought");
  history.older("second");
  assert.equal(history.newer(), "second");
  assert.equal(history.newer(), "half a thought");
  assert.equal(history.browsing(), false);
  assert.equal(history.newer(), null);
});

test("no history: Up has nothing, and the box is left as it is", () => {
  const history = loaded([]);
  assert.equal(history.older("x"), null);
  assert.equal(history.browsing(), false);
});

test("a message sent is the newest, once, and browsing starts afresh", () => {
  const history = loaded(["hello", "older"]);
  history.older("");
  history.record("older");
  assert.equal(history.browsing(), false);
  assert.deepEqual(history.entries, ["older", "hello"]);
  history.record("   ");
  assert.deepEqual(history.entries, ["older", "hello"]);
});

test("what this page sent before the history loaded stays in front of it", () => {
  const history = createHistory();
  history.record("sent here");
  assert.equal(history.loaded(), false);
  history.load(["sent here", "from before"]);
  assert.deepEqual(history.entries, ["sent here", "from before"]);
});

const box = (value, start, end = start) => ({ value, selectionStart: start, selectionEnd: end });

test("Up leaves the text only from the first line, Down only from the last", () => {
  assert.equal(onFirstLine(box("one\ntwo", 2)), true);
  assert.equal(onFirstLine(box("one\ntwo", 5)), false);
  assert.equal(onLastLine(box("one\ntwo", 5)), true);
  assert.equal(onLastLine(box("one\ntwo", 2)), false);
  // A selection is the arrows' own.
  assert.equal(onFirstLine(box("one", 0, 2)), false);
  assert.equal(onFirstLine(box("", 0)), true);
});
