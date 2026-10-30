// What the test editor's Text layout (TestsLive.Editor.TextMode) offers
// while a mock or a spy is edited as YAML: the test dialect of the Text
// layouts' shared core (yaml_text.js), as plain data, tested on its own
// (test_completions.test.mjs).
//
// `schema` is what the server sends (`TestsLive.Editor.TextMode.schema/1`):
// the test's own fields (the `Test` resource's descriptions), a response
// header row's keys, the assertions' top keys and the condition types.
// Inside a mock's `response_script: |` block the Lua editor's own
// completions and docs apply instead.

import {
  blockKey,
  conditionFields,
  conditionTemplates,
  entry,
  itemKeys,
  luaLinesFor,
  pathNames,
  textCompletions,
  textHover,
  unquote,
} from "./yaml_text.js";

// A mock's response script: Lua.
export const LUA_KEY = blockKey("response_script");

// The indices of the lines that hold the response script.
export const luaLines = (lines) => luaLinesFor(lines, LUA_KEY);

// What holds a key at `path`: the test ("top"), a condition, a response
// header row, the assertions' top map, or nothing known.
export function mappingAt(lines, path, _schema) {
  const names = pathNames(path);
  if (names.length === 0) return { kind: "top" };

  if (names.length === 2 && names[1] === "[]") {
    const keys = itemKeys(lines, path[1].line);
    if (names[0] === "conditions") return { kind: "condition", keys };
    if (names[0] === "response_headers") return { kind: "header", keys };
  }

  if (names.length === 1 && names[0] === "assertions") return { kind: "assertions" };
  return { kind: null };
}

export function fieldsOf(mapping, schema) {
  switch (mapping.kind) {
    case "top":
      return schema.fields || [];
    case "condition":
      return conditionFields(unquote(mapping.keys.type), schema);
    case "header":
      return schema.header || [];
    case "assertions":
      return schema.assertions || [];
    default:
      return [];
  }
}

export function entryTemplates(mapping, schema) {
  switch (mapping.kind) {
    case "condition":
      return conditionTemplates(schema);
    case "header":
      return [entry("header", "name, value", "name: ${name}\n  value: ${}", "A header the mock answers with.")];
    default:
      return [];
  }
}

export const TEST = { luaKey: LUA_KEY, mappingAt, fieldsOf, entryTemplates };

// Completions at the end of `textBefore` (line `index`'s text up to the
// cursor): `{from, options}`, `{lua: true}` in the response script, or
// null.
export const testCompletions = (lines, index, textBefore, schema) =>
  textCompletions(lines, index, textBefore, schema, TEST);

// The doc of the key under column `col` of line `index`, or null;
// `{lua: true}` in the response script.
export const testHover = (lines, index, col, schema) => textHover(lines, index, col, schema, TEST);
