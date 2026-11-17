// Tests for the OpenAPI document's completion and hover (openapi_core.js).
// Run with `node --test assets/js/lua_editor/openapi_core.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { completions, hoverAt } from "./openapi_core.js";

// The text with "|" taken out, and where it was.
const at = (text) => [text.replace("|", ""), text.indexOf("|")];
const labels = (result) => (result ? result.options.map((o) => o.label) : []);

test("the root offers the document's fields not written yet", () => {
  const result = completions(...at("openapi: 3.1.0\n|"));
  const names = labels(result);
  assert.ok(names.includes("info") && names.includes("paths") && names.includes("components"));
  assert.ok(!names.includes("openapi"));
  const info = result.options.find((o) => o.label === "info");
  assert.equal(info.apply, "info:\n  ");
  assert.match(info.info, /title/);
});

test("an object's fields, by where the cursor is", () => {
  const text = "info:\n  title: Shop\n  |";
  const names = labels(completions(...at(text)));
  assert.ok(names.includes("version") && names.includes("contact"));
  assert.ok(!names.includes("title"));

  const op = "paths:\n  /orders/{id}:\n    get:\n      |";
  const opNames = labels(completions(...at(op)));
  assert.ok(opNames.includes("responses") && opNames.includes("parameters") && opNames.includes("operationId"));

  const path = labels(completions(...at("paths:\n  /orders:\n    |")));
  assert.ok(path.includes("get") && path.includes("post") && path.includes("parameters"));
});

test("a list's item is its object", () => {
  const text = "paths:\n  /a:\n    get:\n      parameters:\n        - |";
  const names = labels(completions(...at(text)));
  assert.ok(names.includes("name") && names.includes("in") && names.includes("schema"));
  const list = completions(...at("info:\n  title: A\n|")).options.find((o) => o.label === "servers");
  assert.equal(list.apply, "servers:\n  - ");
});

test("a map's usual names: statuses, media types", () => {
  const statuses = labels(completions(...at("paths:\n  /a:\n    get:\n      responses:\n        '200':\n          description: OK\n        |")));
  assert.ok(statuses.includes("404") && statuses.includes("default"));
  assert.ok(!statuses.includes("200"));

  const media = labels(
    completions(...at("paths:\n  /a:\n    get:\n      responses:\n        '200':\n          content:\n            |")),
  );
  assert.ok(media.includes("application/json"));
});

test("a field's values", () => {
  assert.deepEqual(labels(completions(...at("paths:\n  /a:\n    get:\n      parameters:\n        - in: |"))), [
    "query",
    "header",
    "path",
    "cookie",
  ]);
  assert.deepEqual(labels(completions(...at("paths:\n  /a:\n    get:\n      deprecated: |"))), ["true", "false"]);
  assert.ok(labels(completions(...at("openapi: |"))).includes("3.1.0"));
});

test("a reference names the document's components and the stored schemas", () => {
  const text =
    "components:\n  parameters:\n    Id:\n      name: id\n  schemas:\n    Order:\n      type: object\n" +
    "paths:\n  /a:\n    get:\n      parameters:\n        - $ref: |";
  assert.deepEqual(labels(completions(...at(text))), ["#/components/parameters/Id"]);

  const schema =
    "components:\n  schemas:\n    Order:\n      type: object\n" +
    "paths:\n  /a:\n    get:\n      responses:\n        '200':\n          content:\n            application/json:\n              schema:\n                $ref: |";
  assert.deepEqual(labels(completions(...at(schema), { names: ["shop/Order"] })), [
    "registry:shop/Order",
    "#/components/schemas/Order",
  ]);
});

test("inside a schema, the JSON Schema editor's keywords, indented in place", () => {
  const text = "components:\n  schemas:\n    Order:\n      type: object\n      |";
  const result = completions(...at(text));
  const names = labels(result);
  assert.ok(names.includes("properties") && names.includes("required"));
  const properties = result.options.find((o) => o.label === "properties");
  assert.equal(properties.apply, "properties:\n        ");
  assert.equal(result.from, text.indexOf("|"));

  const typeValue = "components:\n  schemas:\n    Order:\n      type: |";
  assert.ok(labels(completions(...at(typeValue))).includes("object"));
});

test("hover explains a field, and a schema keyword", () => {
  const text = "paths:\n  /a:\n    get:\n      operationId: list";
  const doc = hoverAt(text, text.indexOf("operationId") + 2);
  assert.equal(doc.label, "operationId");
  assert.match(doc.info, /unique/);

  const schema = "components:\n  schemas:\n    Order:\n      minLength: 1";
  const kw = hoverAt(schema, schema.indexOf("minLength") + 1);
  assert.equal(kw.label, "minLength");
  assert.equal(schema.slice(kw.from, kw.to), "minLength");
});

test("an extension and the dependencies block are left alone", () => {
  assert.equal(completions(...at("x-custom:\n  |")), null);
  assert.ok(!labels(completions(...at("|"))).includes("x-alternera-dependencies"));
});
