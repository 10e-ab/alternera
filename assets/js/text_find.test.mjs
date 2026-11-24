// Tests for find in rendered text (text_find.js). Run with Node's own
// runner: `node --test assets/js/text_find.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";

import { centreDelta, findMatches, LARGE_TEXT, locate, mirrorStyle, TextareaFinder } from "./text_find.js";

test("finds every case-insensitive match, non-overlapping", () => {
  assert.deepEqual(findMatches('{"Id": 1, "id": 2}', "ID"), [
    [2, 4],
    [11, 13],
  ]);
  assert.deepEqual(findMatches("aaaa", "aa"), [
    [0, 2],
    [2, 4],
  ]);
  assert.deepEqual(findMatches("abc", ""), []);
  assert.deepEqual(findMatches("abc", "x"), []);
});

test("keeps offsets where lower case changes length", () => {
  // "İ" lowers to two code units; it is kept as it is.
  assert.deepEqual(findMatches("İab", "ab"), [[1, 3]]);
});

// Three text nodes, as a colorized body splits them: "{" "\"id\"" ": 1}",
// with an empty one between the last two.
const starts = [0, 1, 5, 5];
const lengths = [1, 4, 0, 4];

test("a match's start lands in the node it begins", () => {
  assert.deepEqual(locate(starts, lengths, 0, false), [0, 0]);
  assert.deepEqual(locate(starts, lengths, 1, false), [1, 0]);
  assert.deepEqual(locate(starts, lengths, 3, false), [1, 2]);
  assert.deepEqual(locate(starts, lengths, 5, false), [3, 0]);
});

test("a match's end lands in the node it ends", () => {
  assert.deepEqual(locate(starts, lengths, 1, true), [0, 1]);
  assert.deepEqual(locate(starts, lengths, 5, true), [1, 4]);
  assert.deepEqual(locate(starts, lengths, 7, true), [3, 2]);
});

test("a rect in view needs no scroll; one out of view is centred", () => {
  const box = { top: 100, bottom: 300, height: 200 };
  assert.equal(centreDelta({ top: 150, bottom: 170, height: 20 }, box), 0);
  // 400 - 100 - 100 + 10: the rect's middle lands on the box's.
  assert.equal(centreDelta({ top: 400, bottom: 420, height: 20 }, box), 210);
  assert.equal(centreDelta({ top: 40, bottom: 60, height: 20 }, box), -150);
});

const computed = {
  boxSizing: "border-box",
  fontFamily: "monospace",
  fontSize: "12px",
  lineHeight: "16px",
  paddingTop: "8px",
  paddingRight: "10px",
  paddingBottom: "8px",
  paddingLeft: "10px",
  borderTopWidth: "1px",
  borderRightWidth: "1px",
  borderBottomWidth: "1px",
  borderLeftWidth: "1px",
};

test("a mirror copies the font and box and makes room for the scrollbar", () => {
  const style = mirrorStyle(computed, {
    offsetLeft: 4,
    offsetTop: 24,
    offsetWidth: 300,
    offsetHeight: 200,
    // 300 - 2 of borders - 15 of scrollbar.
    clientWidth: 283,
  });
  assert.equal(style.fontFamily, "monospace");
  assert.equal(style.lineHeight, "16px");
  assert.equal(style.paddingRight, "25px");
  assert.equal(style.paddingLeft, "10px");
  assert.deepEqual([style.left, style.top, style.width, style.height], ["4px", "24px", "300px", "200px"]);
  // No scrollbar: the padding as it is.
  assert.equal(mirrorStyle(computed, { offsetWidth: 300, clientWidth: 298 }).paddingRight, "10px");
});

// A page of plain objects for TextareaFinder: a textarea and its mirror in
// one wrapper, the observers recorded, the inner finder a stub.
function page(value = "alpha beta alpha") {
  const observers = [];
  globalThis.MutationObserver = class {
    constructor(callback) {
      this.callback = callback;
      this.target = null;
      observers.push(this);
    }
    observe(target) {
      this.target = target;
    }
    disconnect() {
      this.target = null;
    }
  };
  let styleReads = 0;
  globalThis.getComputedStyle = () => {
    styleReads++;
    return computed;
  };
  const element = (props) => ({
    listeners: {},
    style: {},
    addEventListener(type, fn) {
      this.listeners[type] = fn;
    },
    removeEventListener(type, fn) {
      if (this.listeners[type] === fn) delete this.listeners[type];
    },
    contains(node) {
      return node === this;
    },
    ...props,
  });
  const wrapper = {};
  const textarea = element({ id: "body", value, offsetWidth: 300, clientWidth: 298, scrollTop: 0, parentElement: wrapper });
  const mirror = element({ id: "body-find-mirror", hidden: true, textContent: "" });
  const ids = { body: textarea, "body-find-mirror": mirror };
  globalThis.document = { getElementById: (id) => ids[id] || null };
  const finds = [];
  const stub = { find: (term, index) => finds.push([term, index]), destroy() {} };
  const finder = new TextareaFinder("body", () => {}, () => stub);
  return { finder, textarea, mirror, ids, observers, finds, styleReads: () => styleReads };
}

const settle = (ms = 30) => new Promise((resolve) => setTimeout(resolve, ms));

test("a find fills and shows the mirror with the textarea's text", () => {
  const { finder, textarea, mirror, finds } = page();
  finder.find("alpha", 0);
  assert.equal(mirror.hidden, false);
  assert.equal(mirror.textContent, "alpha beta alpha\u200b");
  assert.equal(mirror.style.width, "300px");
  assert.deepEqual(finds, [["alpha", 0]]);
  assert.equal(typeof textarea.listeners.input, "function");
  finder.destroy();
});

test("typing that comes together syncs the mirror once", async () => {
  const { finder, textarea, mirror, styleReads } = page();
  finder.find("alpha", 0);
  const before = styleReads();
  for (const value of ["alpha b", "alpha be", "alpha bet"]) {
    textarea.value = value;
    textarea.listeners.input();
  }
  await settle();
  assert.equal(styleReads() - before, 1);
  assert.equal(mirror.textContent, "alpha bet\u200b");
  finder.destroy();
});

test("a long text is synced once typing pauses", async () => {
  const { finder, textarea, mirror } = page();
  finder.find("alpha", 0);
  textarea.value = "a".repeat(LARGE_TEXT + 1);
  textarea.listeners.input();
  await settle();
  assert.equal(mirror.textContent, "alpha beta alpha\u200b");
  await settle(160);
  assert.equal(mirror.textContent.length, LARGE_TEXT + 2);
  finder.destroy();
});

test("a patch that brings another textarea moves the finder to it", async () => {
  const { finder, textarea, mirror, ids, observers } = page();
  finder.find("beta", 0);
  const patches = observers.find((o) => o.target === textarea.parentElement);
  assert.ok(patches, "the wrapper is observed");
  const replaced = { ...textarea, listeners: {}, value: "beta gamma" };
  ids.body = replaced;
  // The mirror's own changes are left out.
  patches.callback([{ target: mirror }]);
  assert.equal(finder.pending, null);
  patches.callback([{ target: replaced }]);
  await settle();
  assert.equal(mirror.textContent, "beta gamma\u200b");
  assert.equal(typeof replaced.listeners.input, "function");
  assert.equal(textarea.listeners.input, undefined);
  finder.destroy();
});

test("destroy empties and hides the mirror and leaves the textarea", () => {
  const { finder, textarea, mirror } = page();
  finder.find("alpha", 0);
  finder.destroy();
  assert.equal(mirror.hidden, true);
  assert.equal(mirror.textContent, "");
  assert.deepEqual(textarea.listeners, {});
});

test("Ctrl/Cmd+F takes the selection's first line", () => {
  const { finder, textarea } = page("one two\nthree");
  Object.assign(textarea, { selectionStart: 4, selectionEnd: 13 });
  assert.equal(finder.selected(), "two");
  Object.assign(textarea, { selectionStart: 2, selectionEnd: 2 });
  assert.equal(finder.selected(), "");
  finder.destroy();
});
