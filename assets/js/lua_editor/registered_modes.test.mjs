// Tests for the languages plugins register (registered_modes.js). Run with
// Node's own runner: `node --test assets/js/lua_editor/registered_modes.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { lua } from "@codemirror/legacy-modes/mode/lua";
import { registeredMode } from "./registered_modes.js";

test("a registered language gives its parser and format syntax", () => {
  const registry = { lua54: { parser: lua, formatSyntax: "lua54" } };
  assert.deepEqual(registeredMode("lua54", registry), { parser: lua, formatSyntax: "lua54" });
});

test("a registration without a format syntax has none", () => {
  const registry = { javascript: { parser: { token: () => null } } };
  assert.equal(registeredMode("javascript", registry).formatSyntax, null);
});

test("an unknown language, no language or no registry is null", () => {
  assert.equal(registeredMode("cobol", { lua54: { parser: lua } }), null);
  assert.equal(registeredMode(undefined, { lua54: { parser: lua } }), null);
  assert.equal(registeredMode("lua54", undefined), null);
});

test("an inherited key is not a registration", () => {
  assert.equal(registeredMode("toString", {}), null);
});

test("a registration without a token function is refused and logged", (t) => {
  const logged = t.mock.method(console, "error", () => {});
  assert.equal(registeredMode("broken", { broken: { parser: {} } }), null);
  assert.equal(registeredMode("empty", { empty: null }), null);
  assert.equal(logged.mock.callCount(), 2);
});

test("reads the page's registry by default", () => {
  globalThis.AlterneraProxyEditorModes = { lua54: { parser: lua } };
  try {
    assert.equal(registeredMode("lua54").parser, lua);
  } finally {
    delete globalThis.AlterneraProxyEditorModes;
  }
});
