// Tests for when the assistant transcript follows new rows. No test runner
// in assets/: run with Node's own, `node --test assets/js/assistant_follow.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { following } from "./assistant_follow.js";

// A transcript of 2,000 px in a 500 px box, which the hook scrolled to the
// bottom (1,500).
const box = { scrollHeight: 2000, clientHeight: 500, ownTop: 1500 };

test("the event of the hook's own scroll keeps following, even after the box got shorter", () => {
  // The footer grew by 120 px before the event arrived: a 120 px gap that
  // nobody scrolled.
  assert.equal(following({ ...box, follow: true, scrollTop: 1500, clientHeight: 380 }), true);
});

test("a scroll up from where the hook put it stops following", () => {
  assert.equal(following({ ...box, follow: true, scrollTop: 1200 }), false);
});

test("a small scroll up, still near the bottom, keeps following", () => {
  assert.equal(following({ ...box, follow: true, scrollTop: 1480 }), true);
});

test("reaching the bottom again follows again", () => {
  assert.equal(following({ ...box, follow: false, scrollTop: 1500 }), true);
});

test("a scroll down that stops short of the bottom does not follow again", () => {
  assert.equal(following({ ...box, follow: false, scrollTop: 1300, ownTop: 1500 }), false);
});

test("the browser pulling the box down when it grows taller keeps following", () => {
  // The footer shrank: the box is 620 px and the browser clamped scrollTop.
  assert.equal(following({ ...box, follow: true, scrollTop: 1380, clientHeight: 620 }), true);
});

test("before the hook's first scroll, a scroll event changes nothing", () => {
  assert.equal(following({ ...box, follow: true, scrollTop: 0, ownTop: null }), true);
});
