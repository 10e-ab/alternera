// Tests for the `${…}` completion of a JSON body template. No test runner
// in assets/: run with Node's own,
// `node --test assets/js/lua_editor/template_completions.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { templateToken, restLength, templateOptions } from "./template_completions.js";

test("a reference before the cursor is completed from its ${", () => {
  assert.deepEqual(templateToken('{"id": "${steps.lo'), { from: 8, query: "steps.lo" });
  assert.deepEqual(templateToken("${"), { from: 0, query: "" });
});

test("outside a reference nothing is offered unless asked for", () => {
  assert.equal(templateToken('{"id": "x'), null);
  assert.equal(templateToken('{"id": "${var.a}", "b'), null);
  assert.deepEqual(templateToken('{"id": ', true), { from: 7, query: "" });
});

test("a pick replaces the rest of the name and its closing brace", () => {
  assert.equal(restLength('}"'), 1);
  assert.equal(restLength('ar.name}", "x": 1'), 8);
  assert.equal(restLength('"'), 0);
});

test("options are written out as references, whole values left out", () => {
  const options = templateOptions([
    { value: "method", label: "${method}", description: "The request's method" },
    { value: "application/json", literal: true },
  ]);

  assert.deepEqual(
    options.map((option) => [option.label, option.detail]),
    [["${method}", "The request's method"]]
  );
});
