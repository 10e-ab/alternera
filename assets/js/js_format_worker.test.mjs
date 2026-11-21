// js_format_worker.js under Node: the worker's message handler, with
// `self` standing in for the worker's global.
import { test } from "node:test";
import assert from "node:assert/strict";

const replies = [];
globalThis.self = { postMessage: (message) => replies.push(message) };
await import("./js_format_worker.js");

async function format(source) {
  replies.length = 0;
  await self.onmessage({ data: { id: 7, source } });
  return replies[0];
}

test("formats a step's source, a top-level return included", async () => {
  const reply = await format(
    "const d=JSON.parse(request.body);if(!d.id){return}\nreturn {body:JSON.stringify({id:d.id}),contentType:'application/json'}",
  );

  assert.deepEqual(reply, {
    id: 7,
    source:
      "const d = JSON.parse(request.body);\nif (!d.id) {\n  return;\n}\n" +
      'return { body: JSON.stringify({ id: d.id }), contentType: "application/json" };\n',
  });
});

test("a source that does not parse is invalid, and kept by the editor", async () => {
  assert.deepEqual(await format("return {"), { id: 7, error: "invalid" });
});

test("an empty source stays empty", async () => {
  assert.deepEqual(await format(""), { id: 7, source: "" });
});
