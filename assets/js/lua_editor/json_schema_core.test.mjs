// Tests for the JSON Schema editor's knowledge. No test runner in assets/:
// run with Node's own, `node --test assets/js/lua_editor/json_schema_core.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { parse, cursorContext, completions, hoverAt, lint, closest, roleAt } from "./json_schema_core.js";

// The text with its "|" taken out, and where it was.
function at(marked) {
  const pos = marked.indexOf("|");
  return [marked.slice(0, pos) + marked.slice(pos + 1), pos];
}

const labels = (result) => (result ? result.options.map((o) => o.label) : []);

test("a parse keeps offsets and names the first syntax error", () => {
  const { tree } = parse('{"type": "object", "required": ["id"]}');
  assert.equal(tree.kind, "object");
  assert.deepEqual(
    tree.entries.map((e) => [e.key, e.keyFrom]),
    [
      ["type", 1],
      ["required", 19],
    ],
  );

  const { error } = parse('{"type": "object",}');
  assert.match(error.message, /comma before \}/);
  assert.equal(error.from, 17);

  assert.match(parse('{"type": object}').error.message, /object is not JSON/);
  assert.match(parse('{"type" "x"}').error.message, /colon is expected/);
});

test("the role of a path follows the keywords", () => {
  assert.equal(roleAt([]), "schema");
  assert.equal(roleAt(["properties"]), "map");
  assert.equal(roleAt(["properties", "id"]), "schema");
  assert.equal(roleAt(["anyOf", 0]), "schema");
  assert.equal(roleAt(["items"]), "items");
  assert.equal(roleAt(["items", "properties", "sku"]), "schema");
  assert.equal(roleAt(["enum"]), "data");
  assert.equal(roleAt(["default", "x"]), "data");
});

test("the cursor's place: a key or a value, and of what", () => {
  let [text, pos] = at('{"properties": {"id": {"ty|');
  let ctx = cursorContext(text, pos);
  assert.equal(ctx.at, "key");
  assert.deepEqual(ctx.path, ["properties", "id"]);
  assert.equal(ctx.prefix, "ty");
  assert.equal(ctx.quoted, true);

  [text, pos] = at('{"type": |');
  ctx = cursorContext(text, pos);
  assert.equal(ctx.at, "value");
  assert.equal(ctx.key, "type");

  [text, pos] = at('{"required": ["id", |');
  ctx = cursorContext(text, pos);
  assert.equal(ctx.container, "array");
  assert.deepEqual(ctx.path, ["required"]);
  assert.equal(ctx.index, 1);
});

test("keywords are offered where a schema's keys go, not the ones typed", () => {
  const [text, pos] = at('{"type": "object", "pro|');
  const result = completions(text, pos);
  assert.ok(labels(result).includes("properties"));
  assert.ok(!labels(result).includes("type"));
  const props = result.options.find((o) => o.label === "properties");
  assert.equal(props.apply, 'properties": {}');
  // From after the opening quote; the closing one the editor typed is
  // taken too.
  assert.equal(result.from, pos - 3);
  assert.equal(completions('{"pro"}', 5).to, 6);
  assert.equal(completions('{"pro', 5).to, 5);
  // Not in quotes yet: the pick brings them.
  assert.equal(completions("{ ", 2).options.find((o) => o.label === "type").apply, '"type": ');
});

test("no keywords where property names go, or inside data", () => {
  assert.equal(completions(...at('{"properties": {|')), null);
  assert.equal(completions(...at('{"default": {"|')), null);
});

test("type, format and $schema values", () => {
  assert.ok(labels(completions(...at('{"type": |'))).includes("integer"));
  assert.equal(completions(...at('{"type": |')).options[0].apply, '"object"');
  assert.equal(completions(...at('{"type": "obj|')).options[0].apply, "object");
  assert.ok(labels(completions(...at('{"type": ["string", |'))).includes("null"));
  assert.ok(labels(completions(...at('{"format": "|'))).includes("date-time"));
  assert.ok(labels(completions(...at('{"$schema": |'))).some((l) => l.includes("2020-12")));
});

test("$ref offers the stored schemas and this schema's own definitions", () => {
  const text = '{"$defs": {"Money": {}}, "properties": {"total": {"$ref": "|"}}}';
  const [doc, pos] = at(text);
  const { tree } = parse(doc);
  const result = completions(doc, pos, { names: ["orders/Line"], tree });
  assert.deepEqual(labels(result), ["registry:orders/Line", "#/$defs/Money"]);
});

test("required offers the sibling properties not listed yet", () => {
  const full = '{"properties": {"id": {}, "name": {}, "note": {}}, "required": ["id", ""]}';
  const { tree } = parse(full);
  const [text, pos] = at('{"properties": {"id": {}, "name": {}, "note": {}}, "required": ["id", "|');
  assert.deepEqual(labels(completions(text, pos, { tree })), ["name", "note"]);
});

test("hover shows a keyword's doc, only on a schema's key", () => {
  const text = '{"minLength": 1, "default": {"minLength": 2}}';
  const doc = hoverAt(text, 3);
  assert.equal(doc.label, "minLength");
  assert.match(doc.info, /least length/);
  assert.equal(hoverAt(text, text.lastIndexOf("minLength") + 2), null);
});

test("lint: unknown keywords with the closest one, and bad types", () => {
  const problems = lint('{"type": "obj", "propertes": {}}');
  assert.deepEqual(
    problems.map((p) => [p.severity, p.message]),
    [
      ["error", '"obj" is not a type: use object, array, string, number, integer, boolean, null'],
      ["warning", '"propertes" is not a JSON Schema keyword; did you mean "properties"? It is ignored as it is'],
    ],
  );
  assert.equal(closest("minLenght"), "minLength");
  assert.equal(closest("customAnnotation"), null);
});

test("lint: references to the registry and inside the document", () => {
  const text = JSON.stringify({
    $defs: { Money: {} },
    properties: {
      a: { $ref: "registry:orders/Line" },
      b: { $ref: "registry:orders/Nope" },
      c: { $ref: "#/$defs/Money" },
      d: { $ref: "#/$defs/Gone" },
      e: { $ref: "registry:self/Me" },
    },
  });
  const messages = lint(text, { names: ["orders/Line"], self: "self/Me" }).map((p) => p.message);
  assert.deepEqual(messages, ["no schema named orders/Nope in the registry", "nothing at #/$defs/Gone in this schema"]);
  // Without the names nothing is said about the registry.
  assert.deepEqual(
    lint(text).map((p) => p.message),
    ["nothing at #/$defs/Gone in this schema"],
  );
});

test("lint: required properties that are not declared, old drafts, syntax", () => {
  const messages = (text) => lint(text).map((p) => p.message);
  assert.deepEqual(messages('{"properties": {"id": {}}, "required": ["id", "nme"]}'), [
    "nme is required but not among the properties",
  ]);
  assert.match(messages('{"$schema": "http://json-schema.org/draft-04/schema#"}')[0], /drafts 4 and 6/);
  assert.match(messages('{"type": "object"')[0], /comma or \} is expected/);
  assert.deepEqual(messages("[]"), ["A stored schema is a JSON object"]);
  // Data is not linted.
  assert.deepEqual(messages('{"enum": [{"typo": 1}], "default": {"type": "x"}}'), []);
});

test("lint: keywords of every supported draft are known", () => {
  const text = JSON.stringify({
    $anchor: "order",
    $dynamicAnchor: "node",
    properties: { next: { $dynamicRef: "#node" }, raw: { type: "string", contentSchema: { type: "object" } } },
    dependencies: { card: ["billing"] },
  });
  assert.deepEqual(lint(text), []);
});

test("lint: a % that starts no escape is marked, not thrown", () => {
  const text = '{"$defs": {"a": {}}, "properties": {"x": {"$ref": "#/$defs/100%"}, "y": {"type": "obj"}}}';
  const messages = lint(text).map((p) => p.message);
  assert.ok(messages.some((m) => /% that starts no escape/.test(m)));
  // The other marks stay.
  assert.ok(messages.some((m) => /"obj" is not a type/.test(m)));
});

test("lint: required names another keyword may declare are not flagged", () => {
  const messages = (text) => lint(text).map((p) => p.message);
  assert.deepEqual(messages('{"properties": {"id": {}}, "patternProperties": {"^x-": {}}, "required": ["x-trace"]}'), []);
  assert.deepEqual(messages('{"properties": {"id": {}}, "additionalProperties": true, "required": ["extra"]}'), []);
  assert.deepEqual(messages('{"allOf": [{"properties": {"id": {}}}], "properties": {}, "required": ["id"]}'), []);
  // additionalProperties false still holds every name to the properties.
  assert.deepEqual(messages('{"properties": {"id": {}}, "additionalProperties": false, "required": ["nme"]}'), [
    "nme is required but not among the properties",
  ]);
});
