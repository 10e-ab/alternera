import test from "node:test";
import assert from "node:assert/strict";

import { ownsShortcut, sendHint, sendShortcut } from "./replay_send.js";

test("Cmd+Enter sends on a Mac, and Ctrl+Enter does not", () => {
  assert.equal(sendShortcut({ key: "Enter", metaKey: true }, true), true);
  assert.equal(sendShortcut({ key: "Enter", ctrlKey: true }, true), false);
});

test("Ctrl+Enter sends elsewhere, and the Windows key does not", () => {
  assert.equal(sendShortcut({ key: "Enter", ctrlKey: true }, false), true);
  assert.equal(sendShortcut({ key: "Enter", metaKey: true }, false), false);
});

test("a plain or otherwise modified Enter, or another key, does not", () => {
  assert.equal(sendShortcut({ key: "Enter" }, false), false);
  assert.equal(sendShortcut({ key: "Enter", ctrlKey: true, shiftKey: true }, false), false);
  assert.equal(sendShortcut({ key: "Enter", ctrlKey: true, altKey: true }, false), false);
  assert.equal(sendShortcut({ key: "k", ctrlKey: true }, false), false);
});

test("an Enter that ends an input-method composition does not", () => {
  assert.equal(sendShortcut({ key: "Enter", ctrlKey: true, isComposing: true }, false), false);
  assert.equal(sendShortcut({ key: "Enter", ctrlKey: true, keyCode: 229 }, false), false);
});

test("the hint names the platform's keys", () => {
  assert.equal(sendHint(true), "Send (⌘↵)");
  assert.equal(sendHint(false), "Send (Ctrl+↵)");
});

const element = (matches = []) => ({
  closest: (selector) => (matches.some((match) => selector.includes(match)) ? {} : null),
});
const scope = (inside = []) => ({ contains: (target) => inside.includes(target) });

test("a key inside the Replay is its own, a field of the Replay's or not", () => {
  const field = element(["input", "data-replay-scope"]);
  assert.equal(ownsShortcut(field, scope([field]), scope()), true);
});

test("a key with the focus on the frame goes to the first Replay", () => {
  const tab = element();
  const first = scope();
  assert.equal(ownsShortcut(tab, first, first), true);
  assert.equal(ownsShortcut(tab, scope(), first), false);
});

test("another Replay and a field outside keep the key", () => {
  const first = scope();
  assert.equal(ownsShortcut(element(["data-replay-scope"]), first, first), false);
  assert.equal(ownsShortcut(element(["textarea"]), first, first), false);
});
