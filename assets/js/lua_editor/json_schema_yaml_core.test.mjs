// Tests for the JSON Schema editor's knowledge of a schema written as
// YAML. No test runner in assets/: run with Node's own,
// `node --test assets/js/lua_editor/json_schema_yaml_core.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { parseLine, skippedLines, completions, hoverAt, lint, localRefs, yamlScalar } from "./json_schema_yaml_core.js";

// The text with its "|" taken out, and where it was.
function at(marked) {
  const pos = marked.indexOf("|");
  return [marked.slice(0, pos) + marked.slice(pos + 1), pos];
}

const labels = (result) => (result ? result.options.map((o) => o.label) : []);
const messages = (text, opts) => lint(text, opts).map((d) => d.message);

test("a line reads keys a schema has: $-keywords, quoted names, comments cut", () => {
  assert.equal(parseLine("$ref: registry:Order").key, "$ref");
  assert.equal(parseLine("$ref: registry:Order").value, "registry:Order");
  assert.equal(parseLine('  "200":').key, "200");
  assert.equal(parseLine("  type: string # the id").value, "string");
  assert.equal(parseLine('  type: "null" # quoted').value, '"null"');
  assert.equal(parseLine("  - string").item, "string");
  assert.equal(parseLine("  - type: string").key, "type");
  assert.equal(parseLine("  - type: string").keyCol, 4);
  assert.ok(parseLine("  # a comment: here").blank);
  assert.equal(parseLine("$ref: #/$defs/x").value, "");
  assert.equal(parseLine("$ref: #/$defs/x").rawValue, "#/$defs/x");
});

test("a block scalar's lines and a flow collection's later lines are not structure", () => {
  const lines = ["description: |", "  foo: bar", "", "  baz", "type: object", "enum: [a,", "  b]", "title: x"];
  assert.deepEqual([...skippedLines(lines)], [1, 2, 3, 6]);
});

test("keywords complete where a schema's keys go", () => {
  const [text, pos] = at("type: object\nproperties:\n  id:\n    ty|");
  const result = completions(text, pos);
  assert.ok(labels(result).includes("type"));
  assert.ok(labels(result).includes("format"));
  assert.equal(result.from, pos - 2);

  // Keys already written are left out.
  assert.ok(!labels(completions(...at("type: object\n|"))).includes("type"));
  assert.ok(labels(completions(...at("type: object\n|"))).includes("properties"));
});

test("a keyword's insert puts a schema's value on the next line, indented", () => {
  const result = completions(...at("properties:\n  id:\n    |"));
  const items = result.options.find((o) => o.label === "items");
  assert.equal(items.apply, "items:\n      ");
  const anyOf = result.options.find((o) => o.label === "anyOf");
  assert.equal(anyOf.apply, "anyOf:\n      - ");
  const title = result.options.find((o) => o.label === "title");
  assert.equal(title.apply, "title: ");
});

test("under properties, $defs and the like the keys are names: no keywords", () => {
  assert.equal(completions(...at("properties:\n  |")), null);
  assert.equal(completions(...at("$defs:\n  |")), null);
  assert.equal(completions(...at("examples:\n  - |")), null);
});

test("items, not, additionalProperties and a list of schemas' items are schemas", () => {
  assert.ok(labels(completions(...at("items:\n  |"))).includes("type"));
  assert.ok(labels(completions(...at("not:\n  |"))).includes("type"));
  assert.ok(labels(completions(...at("additionalProperties:\n  |"))).includes("type"));
  assert.ok(labels(completions(...at("allOf:\n  - |"))).includes("$ref"));
  assert.ok(labels(completions(...at("prefixItems:\n  - type: string\n    |"))).includes("format"));
  // A list item's own keys are left out, its siblings' too.
  assert.ok(!labels(completions(...at("anyOf:\n  - type: string\n    |"))).includes("type"));
});

test("values complete after type, format, $schema and $ref", () => {
  assert.deepEqual(labels(completions(...at("type: |"))).slice(0, 3), ["object", "array", "string"]);
  assert.ok(labels(completions(...at("format: da|"))).includes("date-time"));
  assert.ok(labels(completions(...at("$schema: |")))[0].startsWith("https://json-schema.org/draft/2020-12"));

  const refs = completions(...at("$defs:\n  Line:\n    type: object\nproperties:\n  a:\n    $ref: |"), {
    names: ["orders/Order"],
  });
  assert.deepEqual(labels(refs), ["registry:orders/Order", "#/$defs/Line"]);
  // A # starts a comment in YAML: unquoted, the pick brings quotes.
  assert.equal(refs.options[1].apply, '"#/$defs/Line"');
  assert.equal(refs.options[0].apply, "registry:orders/Order");

  // null is YAML's null unquoted.
  assert.equal(completions(...at("type: |")).options.find((o) => o.label === "null").apply, '"null"');
  assert.equal(completions(...at('type: "|')).options.find((o) => o.label === "null").apply, "null");

  // A property's value is not a keyword's.
  assert.equal(completions(...at("properties:\n  type: |")), null);
});

test("a type list's items are types, a required list's the properties not listed", () => {
  assert.ok(labels(completions(...at("type:\n  - string\n  - |"))).includes("integer"));
  const text = "type: object\nproperties:\n  id:\n    type: string\n  name:\n    type: string\nrequired:\n  - id\n  - |";
  assert.deepEqual(labels(completions(...at(text))), ["name"]);
});

test("hover shows a keyword's doc in a schema mapping only", () => {
  const [text, pos] = at("properties:\n  id:\n    for|mat: uuid");
  const doc = hoverAt(text, pos);
  assert.equal(doc.label, "format");
  assert.match(doc.info, /format/);
  assert.equal(text.slice(doc.from, doc.to), "format");

  assert.equal(hoverAt(...at("properties:\n  for|mat:\n    type: string")), null);
  assert.equal(hoverAt(...at("description: |\n  ty|pe: x")), null);
});

test("lint marks unknown keywords with the closest one, in schema mappings only", () => {
  const text = "type: object\nproperties:\n  id:\n    tpye: string\n  format:\n    type: string\nexamples:\n  - foo: 1\n";
  const found = lint(text);
  assert.equal(found.length, 1);
  assert.match(found[0].message, /"tpye" is not a JSON Schema keyword; did you mean "type"/);
  assert.equal(text.slice(found[0].from, found[0].to), "tpye");
  assert.equal(found[0].severity, "warning");

  // A block scalar's lines are its text; a merge key is YAML's.
  assert.deepEqual(messages("description: |\n  nonsense: here\n<<: *base\n"), []);
});

test("lint marks a type that is none, in every form", () => {
  assert.match(messages("type: strng")[0], /"strng" is not a type/);
  assert.match(messages("type: null")[0], /YAML's null/);
  assert.deepEqual(messages('type: "null"'), []);
  assert.deepEqual(messages("type: [string, 'null']"), []);
  assert.match(messages("type: [string, nul]")[0], /"nul" is not a type/);
  assert.match(messages("type:\n  - string\n  - nmber\n")[0], /"nmber" is not a type/);
  const text = "type: [string, nul]";
  const [d] = lint(text);
  assert.equal(text.slice(d.from, d.to), "nul");
  // A property named type is not the keyword.
  assert.deepEqual(messages("properties:\n  type:\n    type: string\n"), []);
});

test("lint marks references that lead nowhere and a # YAML reads as a comment", () => {
  assert.match(messages("$ref: registry:Nope", { names: ["Order"] })[0], /no schema named Nope/);
  assert.deepEqual(messages("$ref: registry:Nope"), []);
  assert.deepEqual(messages("$ref: registry:Order", { names: ["Order"] }), []);
  assert.match(messages('$ref: "#/$defs/Line"')[0], /nothing at #\/\$defs\/Line/);
  assert.deepEqual(messages('$defs:\n  Line:\n    type: object\n$ref: "#/$defs/Line"'), []);
  assert.match(messages("$ref: #/$defs/Line")[0], /comment to YAML/);
});

test("local refs are the top-level $defs and definitions", () => {
  const lines = "$defs:\n  A:\n    type: string\n  B: {}\ndefinitions:\n  C: true\n".split("\n");
  assert.deepEqual(localRefs(lines), ["#/$defs/A", "#/$defs/B", "#/definitions/C"]);
});

test("a scalar is quoted when plain it would read as something else", () => {
  assert.equal(yamlScalar("string"), "string");
  assert.equal(yamlScalar("null"), '"null"');
  assert.equal(yamlScalar("200"), '"200"');
  assert.equal(yamlScalar("#/$defs/A"), '"#/$defs/A"');
  assert.equal(yamlScalar("registry:orders/Order"), "registry:orders/Order");
});
