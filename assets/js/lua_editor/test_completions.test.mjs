// Tests for the test editor's Text layout completion and hover. Run with
// Node's own runner,
// `node --test assets/js/lua_editor/test_completions.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as T from "./test_completions.js";

const schema = {
  fields: [
    { key: "name", description: "The test's name." },
    { key: "type", description: "Mock or spy.", type: "enum", values: ["mock", "spy"] },
    { key: "enabled", description: "Whether it is active.", type: "boolean" },
    { key: "conditions", description: "What it matches." },
    { key: "response_headers", description: "The headers it answers with." },
    { key: "response_script", description: "Lua that builds the answer." },
    { key: "assertions", description: "What a spy checks." },
  ],
  header: [
    { key: "name", description: "The header's name." },
    { key: "value", description: "Its value." },
    { key: "enabled", description: "false keeps it off.", type: "boolean" },
  ],
  assertions: [{ key: "combinator", description: "and or or.", type: "enum", values: ["and", "or"] }],
  conditions: [
    { type: "method", operators: ["equals", "not_equals"], keys: { value: "The method." } },
    { type: "header", operators: ["equals"], keys: { name: "The header.", value: "Its value." } },
  ],
};

const labels = (result) => result.options.map((o) => o.label);

test("top-level keys, without the ones the text has", () => {
  const lines = ["name: x", "ty"];
  const result = T.testCompletions(lines, 1, "ty", schema);
  assert.ok(labels(result).includes("type"));
  assert.ok(!labels(result).includes("name"));
});

test("a field's values after its key", () => {
  const result = T.testCompletions(["type: "], 0, "type: ", schema);
  assert.deepEqual(labels(result), ["mock", "spy"]);
});

test("a new condition offers whole conditions, then a condition's keys by its type", () => {
  const fresh = T.testCompletions(["conditions:", "  - "], 1, "  - ", schema);
  assert.ok(labels(fresh).includes("method condition"));
  assert.ok(fresh.fresh);

  const lines = ["conditions:", "  - type: header", "    "];
  const keys = T.testCompletions(lines, 2, "    ", schema);
  assert.deepEqual(labels(keys).sort(), ["name", "negate", "operator", "value"]);
});

test("a response header row's keys and entry", () => {
  const fresh = T.testCompletions(["response_headers:", "  - "], 1, "  - ", schema);
  assert.ok(labels(fresh).includes("header"));
  const lines = ["response_headers:", "  - name: x-a", "    "];
  assert.deepEqual(labels(T.testCompletions(lines, 2, "    ", schema)), ["value", "enabled"]);
});

test("the response script is Lua", () => {
  const lines = ["response_script: |", "  return {status = 200}", "status_code: 200"];
  assert.deepEqual([...T.luaLines(lines)], [1]);
  assert.deepEqual(T.testCompletions(lines, 1, "  ret", schema), { lua: true });
  assert.deepEqual(T.testHover(lines, 1, 4, schema), { lua: true });
});

test("hover explains a key", () => {
  const doc = T.testHover(["conditions:", "  - type: method"], 1, 5, schema);
  assert.equal(doc.label, "type");
  assert.equal(doc.info, "The condition's type.");
  assert.equal(T.testHover(["name: x"], 0, 1, schema).info, "The test's name.");
});
