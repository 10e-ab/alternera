// Tests for the obj(...) pairing after StyLua. No test runner in assets/:
// run with Node's own, `node --test assets/js/lua_editor/lua_pairs.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { pairObjArgs } from "./lua_pairs.js";

const lines = (...ls) => ls.join("\n");

test("a key and its value share a line, nested obj included", () => {
  const input = lines(
    "local output = obj(",
    '  "id",',
    "  input.id,",
    '  "units",',
    "  obj(",
    '    "time",',
    "    u.time,",
    "    'day',",
    "    u.is_day",
    "  ),",
    '  "list",',
    "  { 1, 2 }",
    ")",
  );
  assert.equal(
    pairObjArgs(input),
    lines(
      "local output = obj(",
      '  "id", input.id,',
      '  "units", obj(',
      '    "time", u.time,',
      "    'day', u.is_day",
      "  ),",
      '  "list", { 1, 2 }',
      ")",
    ),
  );
});

test("a value over several lines keeps its later lines", () => {
  const input = lines(
    "return obj(",
    '  "each",',
    "  function(x)",
    "    return x",
    "  end,",
    '  "n",',
    "  1",
    ")",
  );
  assert.equal(
    pairObjArgs(input),
    lines('return obj(', '  "each", function(x)', "    return x", "  end,", '  "n", 1', ")"),
  );
});

test("a comment between key and value keeps them apart", () => {
  const input = lines("obj(", '  "a",', "  -- why", "  1,", '  "b",', "  2", ")");
  assert.equal(
    pairObjArgs(input),
    lines("obj(", '  "a",', "  -- why", "  1,", '  "b", 2', ")"),
  );
});

test("a key that is not a plain string literal is not paired", () => {
  const input = lines("obj(", "  name,", "  1,", '  "a" .. b,', "  2", ")");
  assert.equal(pairObjArgs(input), input);
});

test("other calls, and a source with a long string, are left alone", () => {
  const call = lines("print(", '  "a",', "  1", ")");
  assert.equal(pairObjArgs(call), call);

  const long = lines("local s = [[obj(]]", "obj(", '  "a",', "  1", ")");
  assert.equal(pairObjArgs(long), long);
});
