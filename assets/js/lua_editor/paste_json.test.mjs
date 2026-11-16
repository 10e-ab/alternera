// Tests for placing pasted JSON's YAML. No test runner in assets/: run
// with Node's own, `node --test assets/js/lua_editor/paste_json.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { pastedJson, pasteEdit } from "./paste_json.js";

const apply = (doc, { from, to, insert }) => doc.slice(0, from) + insert + doc.slice(to);

test("only an object or an array that parses is converted", () => {
  assert.ok(pastedJson('  {"type": "string"}\n'));
  assert.ok(pastedJson("[1, 2]"));
  assert.ok(!pastedJson('"text"'));
  assert.ok(!pastedJson("{type: string}"));
  assert.ok(!pastedJson("type: string"));
});

test("an empty text or a whole selection is replaced", () => {
  assert.deepEqual(pasteEdit("", 0, 0, "type: object\n"), { from: 0, to: 0, insert: "type: object\n" });
  const doc = "type: string\n";
  assert.equal(apply(doc, pasteEdit(doc, 0, doc.length, "type: object\n\n")), "type: object\n");
});

test("after a key's colon the YAML goes on the next lines, two past the key", () => {
  const doc = "properties:\n  id: \n";
  const pos = doc.indexOf("id: ") + 4;
  assert.equal(
    apply(doc, pasteEdit(doc, pos, pos, "type: string\nformat: uuid\n")),
    "properties:\n  id:\n    type: string\n    format: uuid\n",
  );

  // Past a list item's dash.
  const item = "anyOf:\n  - items:";
  assert.equal(apply(item, pasteEdit(item, item.length, item.length, "type: string\n")), "anyOf:\n  - items:\n      type: string");
});

test("at an indented blank line the lines after the first take its indentation", () => {
  const doc = "properties:\n  id:\n    \n";
  const pos = doc.indexOf("    \n") + 4;
  assert.equal(
    apply(doc, pasteEdit(doc, pos, pos, "type: string\nenum:\n  - a\n")),
    "properties:\n  id:\n    type: string\n    enum:\n      - a\n",
  );
});

test("text after the cursor at a line's start goes below the pasted YAML", () => {
  const doc = "$schema: x\ntype: object\n";
  assert.equal(apply(doc, pasteEdit(doc, 0, 0, "title: A\nrequired:\n  - b\n")), "title: A\nrequired:\n  - b\n$schema: x\ntype: object\n");
  const nested = "items:\n  type: string\n";
  const pos = nested.indexOf("type");
  assert.equal(apply(nested, pasteEdit(nested, pos, pos, "format: uuid\n")), "items:\n  format: uuid\n  type: string\n");
});

test("after a list item's dash the lines after the first line up past the dash", () => {
  const doc = "allOf:\n  - ";
  assert.equal(
    apply(doc, pasteEdit(doc, doc.length, doc.length, "type: object\nrequired:\n  - id\n")),
    "allOf:\n  - type: object\n    required:\n      - id",
  );
  const nested = "- - ";
  assert.equal(apply(nested, pasteEdit(nested, 4, 4, "a: 1\nb: 2\n")), "- - a: 1\n    b: 2");
});
