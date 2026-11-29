// Tests for how the command palette layers and de-duplicates the entries it
// found (palette_entries.js). Run with Node's own runner:
// `node --test assets/js/hooks/palette_entries.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";

import { behaviour, dedupe, layer } from "./palette_entries.js";

// An element as the palette reads it: its tag, attributes, form and, as a
// container, what it holds.
function el(tagName, attrs = {}, { form = null, names = [], holds = [] } = {}) {
  return {
    tagName,
    attributes: Object.entries(attrs).map(([name, value]) => ({ name, value })),
    form,
    names,
    contains: (other) => holds.includes(other),
  };
}

const entry = (label, element, extra = {}) => ({ label, el: element, section: "Steps", kind: "action", ...extra });
const qualifiers = (element) => element.names;
const labels = (items) => items.map((item) => item.label);

test("a link does what its address says", () => {
  assert.equal(behaviour(el("A", { href: "/tests", class: "x" })), "a:/tests");
});

test("a control does what its event and values say, in any attribute order", () => {
  const one = el("BUTTON", { "phx-value-id": "7", "phx-click": "remove", class: "a" });
  const two = el("BUTTON", { class: "b", "phx-click": "remove", "phx-value-id": "7" });
  assert.equal(behaviour(one), behaviour(two));
  assert.notEqual(behaviour(one), behaviour(el("BUTTON", { "phx-click": "remove", "phx-value-id": "8" })));
});

test("a control's form is part of what it does", () => {
  const a = el("BUTTON", { name: "save" }, { form: { id: "a" } });
  const b = el("BUTTON", { name: "save" }, { form: { id: "b" } });
  assert.notEqual(behaviour(a), behaviour(b));
});

test("a control nothing describes does nothing known", () => {
  assert.equal(behaviour(el("BUTTON", { class: "x", "phx-hook": "Copy" })), null);
});

test("entries that do the same thing collapse into the first", () => {
  const first = el("BUTTON", { "phx-click": "go", "phx-value-to": "a" });
  const copy = el("BUTTON", { "phx-click": "go", "phx-value-to": "a" });
  const kept = dedupe([entry("Go to a", first), entry("Go to a", copy)], qualifiers);
  assert.equal(kept.length, 1);
  assert.equal(kept[0].el, first);
  assert.equal(kept[0].label, "Go to a");
});

test("entries of one label that do different things all stay, named by their rows", () => {
  const accept = el("BUTTON", { "phx-click": "remove_header", "phx-value-key": "0" }, { names: ["Accept"] });
  const type = el("BUTTON", { "phx-click": "remove_header", "phx-value-key": "1" }, { names: ["Content-Type"] });
  const kept = dedupe([entry("Remove header", accept), entry("Remove header", type)], qualifiers);
  assert.deepEqual(labels(kept), ["Remove header — Accept", "Remove header — Content-Type"]);
});

test("controls nothing describes are never taken for one another", () => {
  const a = el("BUTTON", { "phx-hook": "Copy" });
  const b = el("BUTTON", { "phx-hook": "Copy" });
  assert.deepEqual(labels(dedupe([entry("Copy", a), entry("Copy", b)], qualifiers)), ["Copy (1)", "Copy (2)"]);
});

test("a field and an action of one label are different entries, each left as it is", () => {
  const field = el("INPUT", { name: "cron" });
  const mode = el("BUTTON", { "phx-click": "mode", "phx-value-mode": "cron" });
  const kept = dedupe([entry("Cron", field, { kind: "field" }), entry("Cron", mode)], qualifiers);
  assert.deepEqual(labels(kept), ["Cron", "Cron"]);
});

test("the same label in two sections stays as it is", () => {
  const a = el("BUTTON", { "phx-click": "clear" });
  const b = el("BUTTON", { "phx-click": "clear_all" });
  const kept = dedupe([entry("Clear", a), entry("Clear", b, { section: "Filters" })], qualifiers);
  assert.deepEqual(labels(kept), ["Clear", "Clear"]);
});

test("with no dialog open every entry stays, in its order, on the page", () => {
  const items = [entry("A", el("BUTTON")), entry("B", el("BUTTON"))];
  const layered = layer(items, { top: null, popovers: [] }, () => false);
  assert.deepEqual(labels(layered), ["A", "B"]);
  assert.deepEqual(layered.map((item) => item.rank), [0, 0]);
  assert.ok(layered.every((item) => item.modal === false));
});

test("an open modal leaves out the page under it, but for its global parts", () => {
  const save = el("BUTTON");
  const header = el("A");
  const page = el("BUTTON");
  const modal = el("DIV", {}, { holds: [save] });
  const global = new Set([header]);
  const layered = layer(
    [entry("Page", page), entry("Header", header), entry("Save", save)],
    { top: modal, popovers: [] },
    (element) => global.has(element),
  );
  assert.deepEqual(labels(layered), ["Save", "Header"]);
  assert.deepEqual(layered.map((item) => item.modal), [true, false]);
});

test("a popover comes before the modal it is over", () => {
  const inModal = el("BUTTON");
  const inPopover = el("BUTTON");
  const modal = el("DIV", {}, { holds: [inModal, inPopover] });
  const popover = el("DIV", {}, { holds: [inPopover] });
  const layered = layer(
    [entry("Modal", inModal), entry("Popover", inPopover)],
    { top: modal, popovers: [popover] },
    () => false,
  );
  assert.deepEqual(labels(layered), ["Popover", "Modal"]);
  assert.deepEqual(layered.map((item) => item.rank), [2, 1]);
});

test("a modal's entry wins over the page's copy of it", () => {
  const onPage = el("BUTTON", { "phx-click": "save" });
  const inModal = el("BUTTON", { "phx-click": "save" });
  const modal = el("DIV", {}, { holds: [inModal] });
  const kept = dedupe(
    layer([entry("Save", onPage), entry("Save", inModal)], { top: null, popovers: [modal] }, () => false),
    qualifiers,
  );
  assert.equal(kept.length, 1);
  assert.equal(kept[0].el, inModal);
});
