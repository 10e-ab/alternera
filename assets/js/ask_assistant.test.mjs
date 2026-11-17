// Tests for Ask the assistant's merge into the message box. No test runner
// in assets/: run with Node's own, `node --test assets/js/ask_assistant.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { mergeDraft } from "./ask_assistant.js";

test("an empty box takes the question as it is", () => {
  assert.equal(mergeDraft("", "Why?"), "Why?");
  assert.equal(mergeDraft(null, "Why?"), "Why?");
  assert.equal(mergeDraft("  \n", "Why?"), "Why?");
});

test("what the box holds stays, the question after a blank line", () => {
  assert.equal(mergeDraft("Look at /ping.\n", "Why?"), "Look at /ping.\n\nWhy?");
});
