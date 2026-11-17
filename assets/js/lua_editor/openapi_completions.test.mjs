// Tests for the x-alternera-dependencies completion of an API
// definition's document. No test runner in assets/: run with Node's own,
// `node --test assets/js/lua_editor/openapi_completions.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { openapiToken, listedDependencies, namespaceOptions, versionOptions } from "./openapi_completions.js";

const choices = [
  {
    namespace: "common",
    name: "Common",
    versions: [
      { version: "1.0.0", released: "2026-11-01" },
      { version: "2.1.0", released: "2026-11-10" },
      { version: "1.2.3", released: "2026-11-05" },
      { version: "2.0.0", released: "2026-11-08" },
    ],
  },
  { namespace: "shop/orders", name: "Orders", versions: [{ version: "0.4.2", released: "2026-11-02" }] },
];

const tokenAt = (text) => {
  const lines = text.split("\n");
  const marker = lines.findIndex((line) => line.includes("|"));
  const before = lines[marker].slice(0, lines[marker].indexOf("|"));
  lines[marker] = lines[marker].replace("|", "");
  return [lines, marker, before];
};

test("the dependencies key is offered at the root while the document lacks it", () => {
  assert.deepEqual(openapiToken(...tokenAt("openapi: 3.1.0\nx-al|")), { kind: "root", from: 0, query: "x-al" });
  assert.equal(openapiToken(...tokenAt("openapi: 3.1.0\ninf|")), null);
  assert.equal(openapiToken(...tokenAt("openapi: 3.1.0\n|")), null);
  assert.deepEqual(openapiToken(...tokenAt("openapi: 3.1.0\n|"), true), { kind: "root", from: 0, query: "" });
  assert.equal(openapiToken(...tokenAt("x-alternera-dependencies:\n  common: ^1.0\nx-|")), null);
});

test("a key in the block offers the namespaces not listed yet", () => {
  const text = "openapi: 3.1.0\nx-alternera-dependencies:\n  common: ^1.0\n  sh|\ninfo:\n  title: A";
  assert.deepEqual(openapiToken(...tokenAt(text)), {
    kind: "namespace",
    from: 2,
    query: "sh",
    listed: ["common"],
  });
  // Outside the block an indented key is not a dependency.
  assert.equal(openapiToken(...tokenAt("info:\n  ti|")), null);
});

test("a key's value offers its ranges", () => {
  const text = "x-alternera-dependencies:\n  common: ^1|\ninfo: {}";
  assert.deepEqual(openapiToken(...tokenAt(text)), { kind: "version", from: 10, query: "^1", namespace: "common" });
  assert.deepEqual(openapiToken(...tokenAt("x-alternera-dependencies:\n  common: |")), {
    kind: "version",
    from: 10,
    query: "",
    namespace: "common",
  });
});

test("the block's listed namespaces end at the next root key", () => {
  const lines = ["x-alternera-dependencies:", "  common: ^1.0", "  # a note", '  "shop/orders": 0.4.2', "info:", "  x: 1"];
  assert.deepEqual(listedDependencies(lines, 0), ["common", "shop/orders"]);
});

test("namespace options leave out the listed ones and name the newest release", () => {
  assert.deepEqual(
    namespaceOptions(choices, ["common"]).map((o) => [o.label, o.detail]),
    [["shop/orders", "Orders, newest 0.4.2"]],
  );
  assert.equal(namespaceOptions(choices).length, 2);
});

test("version options: a caret per major from its newest release, then each release", () => {
  assert.deepEqual(
    versionOptions(choices, "common").map((o) => o.label),
    ["^2.1", "^1.2", "2.1.0", "2.0.0", "1.2.3", "1.0.0"],
  );
  assert.deepEqual(
    versionOptions(choices, "shop/orders").map((o) => o.label),
    ["^0.4.2", "0.4.2"],
  );
  assert.deepEqual(versionOptions(choices, "nothing"), []);
});
