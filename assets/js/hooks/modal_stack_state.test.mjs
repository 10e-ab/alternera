// Tests for the modal stack's logic. No test runner in assets/: run with
// Node's own, `node --test assets/js/hooks/modal_stack_state.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as S from "./modal_stack_state.js";

const A = { key: "pipeline:1", title: "Edit · one", url: "/pipelines/1/edit?return_to=%2Fpipelines" };
const B = { key: "pipeline:2", title: "Edit · two", url: "/pipelines/2/edit?return_to=%2Fpipelines%2F1%2Fedit" };
const C = { key: "executions:x", title: "Executions · x", url: "/monitor?pipeline_executions=x" };

const keys = (s) => s.entries.map((e) => e.key);

test("a modal opened from a page starts a new stack", () => {
  const s = S.mounted(S.emptyStack(), A, "/pipelines", 0);
  assert.deepEqual(keys(s), [A.key]);
  assert.equal(s.base, "/pipelines");
  assert.equal(s.current, A.key);
});

test("a link from inside a modal pushes the next one", () => {
  let s = S.mounted(S.emptyStack(), A, "/pipelines", 0);
  s = S.markPush(s, A.key, 10);
  s = S.destroyed(s, A.key, 20);
  s = S.mounted(s, B, "/ignored", 30);
  assert.deepEqual(keys(s), [A.key, B.key]);
  assert.equal(s.current, B.key);
  assert.equal(s.base, "/pipelines");
  assert.equal(s.pending, null);
});

test("pushing a modal already in the stack moves it to the top", () => {
  let s = S.start("/p", A);
  s = S.push(s, B);
  s = S.markPush(s, B.key, 10);
  s = S.mounted(s, { ...A, url: "/pipelines/1/edit?x=1" }, "/p", 20);
  assert.deepEqual(keys(s), [B.key, A.key]);
  assert.equal(s.entries[1].url, "/pipelines/1/edit?x=1");
});

test("switching to an entry keeps the order and marks it current", () => {
  let s = S.push(S.start("/p", A), B);
  s = S.markSwitch(s, A.key, 10);
  s = S.destroyed(s, B.key, 15);
  s = S.mounted(s, A, "/p", 20);
  assert.deepEqual(keys(s), [A.key, B.key]);
  assert.equal(s.current, A.key);
});

test("closing the top modal pops it; the one beneath becomes current", () => {
  let s = S.push(S.start("/p", A), B);
  s = S.markPop(s, B.key, 10);
  s = S.destroyed(s, B.key, 20);
  assert.deepEqual(keys(s), [A.key]);
  s = S.mounted(s, A, "/p", 30);
  assert.equal(s.current, A.key);
  assert.deepEqual(keys(s), [A.key]);
});

test("a pop landing on a page without a modal goes on to the one beneath", () => {
  let s = S.push(S.start("/p", A), C);
  s = S.markPop(s, C.key, 10);
  s = S.destroyed(s, C.key, 20);
  const { stack, navigate } = S.settledWithoutModal(s, 30);
  assert.equal(navigate, A.url);
  assert.deepEqual(keys(stack), [A.key]);
});

test("closing the last modal ends the stack", () => {
  let s = S.start("/p", A);
  s = S.markPop(s, A.key, 10);
  s = S.destroyed(s, A.key, 20);
  const { stack, navigate } = S.settledWithoutModal(s, 30);
  assert.equal(navigate, null);
  assert.deepEqual(stack, S.emptyStack());
});

test("closing the last modal on the base's page stays there", () => {
  let s = S.start("/monitor?time_range=60", C);
  s = S.markPop(s, C.key, 10);
  s = S.destroyed(s, C.key, 20);
  const { stack, navigate } = S.settledWithoutModal(s, 30, "/monitor?time_range=60&x=1");
  assert.equal(navigate, null);
  assert.deepEqual(stack, S.emptyStack());
});

test("a modal that moved to another page goes back to the base when closed last", () => {
  const home = "/pipelines?pipeline_executions=x";
  let s = S.start("/monitor?time_range=60", C);
  // Edit inside Executions: the entry moves to the Pipelines page.
  s = S.relocate(S.markPush(s, C.key, 10), C.key, home);
  s = S.push(s, A);
  assert.equal(s.entries[0].url, home);

  // The editor's Close patches to Executions there...
  s = S.mounted(S.destroyed(S.markPop(s, A.key, 20), A.key, 21), { ...C, url: home }, "/x", 21);
  assert.deepEqual(keys(s), [C.key]);

  // ...whose Close leaves the Pipelines page without a modal.
  s = S.destroyed(S.markPop(s, C.key, 30), C.key, 31);
  const { stack, navigate } = S.settledWithoutModal(s, 40, "/pipelines");
  assert.equal(navigate, "/monitor?time_range=60");
  assert.deepEqual(stack, S.emptyStack());
});

test("a Close that returns to a modal dropped with × goes past it", () => {
  // Executions (C) beneath the editor (A); × drops C; A's Close returns to C.
  let s = S.push(S.start("/monitor", C), A);
  s = { ...S.remove(s, C.key, 5), popTarget: null };
  s = S.markPop(s, A.key, 10);
  assert.equal(S.droppedReturn(s, C, 20), "/monitor");

  // With a modal left beneath, it goes there.
  let t = S.push(S.push(S.start("/p", B), C), A);
  t = S.markPop({ ...S.remove(t, C.key, 5), popTarget: null }, A.key, 10);
  assert.equal(S.droppedReturn(t, C, 20), B.url);
  assert.deepEqual(keys(S.forgetPop(t, 20)), [B.key]);

  // A modal still in the stack, or no pop, is welcome.
  const u = S.markPop(S.push(S.start("/p", C), A), A.key, 10);
  assert.equal(S.droppedReturn(u, C, 20), null);
  assert.equal(S.droppedReturn(S.push(S.start("/p", B), A), C, 20), null);
});

test("closing down to one modal keeps the stack's frame and strip", () => {
  const small = { ...A, size: "md" };
  const big = { ...C, size: "4xl" };
  let s = S.start("/p", small);
  assert.equal(S.frameSize(s), null);
  assert.equal(S.stacked(s), false);

  s = S.push(s, big);
  assert.equal(S.frameSize(s), "4xl");

  // The big one closes: the small one stays in the big frame, with its strip.
  s = S.remove(s, big.key, 10);
  assert.deepEqual(keys(s), [small.key]);
  assert.equal(S.frameSize(s), "4xl");
  assert.equal(S.stacked(s), true);

  // A new stack starts unframed.
  assert.equal(S.frameSize(S.start("/p", small)), null);
  assert.equal(S.normalize(JSON.parse(JSON.stringify(s))).frame, "4xl");
});

test("an entry recorded with a stale size grows the frame when its modal is on screen", () => {
  let s = S.push(S.start("/p", { ...C, size: "4xl" }), { ...A, size: "4xl" });
  assert.equal(S.frameSize(s), "4xl");
  s = S.settledWithModal(s, { ...A, size: "full" });
  assert.equal(S.frameSize(s), "full");
  assert.equal(S.bigger("4xl", "full"), "full");
  assert.equal(S.bigger("full", "md"), "full");
});

test("relocate moves only the entry named", () => {
  const s = S.relocate(S.push(S.start("/p", A), C), C.key, "/elsewhere");
  assert.deepEqual(s.entries.map((e) => e.url), [A.url, "/elsewhere"]);
});

test("leaving the modals for a plain page ends the stack", () => {
  const s = S.push(S.start("/p", A), B);
  const { stack, navigate } = S.settledWithoutModal(S.destroyed(s, B.key, 5), 10);
  assert.equal(navigate, null);
  assert.equal(stack.entries.length, 0);
});

test("a link followed a moment ago still waits for a late modal", () => {
  let s = S.markPush(S.start("/p", A), A.key, 100);
  s = S.destroyed(s, A.key, 110);
  const { stack } = S.settledWithoutModal(s, 100 + S.LATE_MOUNT_MS - 1);
  assert.deepEqual(keys(stack), [A.key]);
  assert.deepEqual(keys(S.mounted(stack, B, "/x", 200)), [A.key, B.key]);
});

test("a cancelled close keeps the pop for a later close; other markers expire", () => {
  let s = S.markPop(S.start("/p", A), A.key, 10);
  s = S.settledWithModal(s, A, 20);
  assert.equal(s.pending.kind, "pop");

  s = S.markPush(s, A.key, 30);
  s = S.settledWithModal(s, A, 40);
  assert.equal(s.pending, null);

  const late = S.destroyed(S.markPop(S.start("/p", A), A.key, 0), A.key, S.PENDING_TTL_MS + 1);
  assert.deepEqual(keys(late), [A.key]);
});

test("removing an entry that is not on screen leaves the rest", () => {
  const s = S.remove(S.push(S.push(S.start("/p", A), B), C), B.key, 0);
  assert.deepEqual(keys(s), [A.key, C.key]);
});

test("Close all goes to the base and empties the stack", () => {
  const { stack, navigate } = S.closeAll(S.push(S.start("/p", A), B));
  assert.equal(navigate, "/p");
  assert.deepEqual(stack, S.emptyStack());
});

test("normalize turns anything malformed into an empty stack", () => {
  assert.deepEqual(S.normalize(null), S.emptyStack());
  assert.deepEqual(S.normalize({ entries: "no" }), S.emptyStack());
  assert.deepEqual(keys(S.normalize({ entries: [{ key: "a", url: "/a" }, { nope: 1 }] })), ["a"]);
});

test("a stack of two or more takes its biggest modal's size; one keeps its own", () => {
  const editor = { ...A, size: "full" };
  const executions = { ...C, size: "4xl" };
  assert.equal(S.frameSize(S.start("/p", executions)), null);
  assert.equal(S.frameSize(S.push(S.start("/p", executions), editor)), "full");
  assert.equal(S.frameSize(S.push(S.start("/p", editor), executions)), "full");
  assert.equal(S.frameSize(S.push(S.start("/p", { ...B, size: "sm" }), { ...C })), "md");
});

test("normalize keeps an entry's size", () => {
  const s = S.normalize({ entries: [{ key: "a", url: "/a", size: "xl" }, { key: "b", url: "/b" }] });
  assert.deepEqual(s.entries.map((e) => e.size), ["xl", null]);
});

test("servedBy matches a URL's path against the LiveView's route patterns", () => {
  const routes = "/pipelines /pipelines/new /pipelines/:id/edit";
  assert.equal(S.servedBy(routes, "/pipelines/2/edit?return_to=%2Fpipelines%2F1%2Fedit"), true);
  assert.equal(S.servedBy(routes, "/pipelines?pipelines_view=table"), true);
  assert.equal(S.servedBy(routes, "/pipelines/new"), true);
  assert.equal(S.servedBy(routes, "/pipelines/2"), false);
  assert.equal(S.servedBy(routes, "/pipelines//edit"), false);
  assert.equal(S.servedBy(routes, "/pipelines-old"), false);
  assert.equal(S.servedBy(routes, "/monitor?pipeline_executions=x"), false);
  assert.equal(S.servedBy(routes, "http://localhost/pipelines/2/edit"), true);
  assert.equal(S.servedBy(routes, "https://elsewhere.example/pipelines/2/edit"), false);
  assert.equal(S.servedBy("", "/pipelines"), false);
  assert.equal(S.servedBy(undefined, "/pipelines"), false);
  assert.equal(S.servedBy(routes, ""), false);
});

// A patch keeps the modal (and its strip's hook) mounted: the hook sees
// its key change before the browser's URL does, so the entry it adds
// carries the old URL until the patch lands and the entry is refreshed.
test("a patched link: the same modal takes the next key, then its URL", () => {
  let s = S.markPush(S.start("/pipelines", A), A.key, 10);
  s = S.mounted(S.destroyed(s, A.key, 11), { ...B, url: A.url }, "/pipelines", 11);
  assert.deepEqual(keys(s), [A.key, B.key]);
  assert.equal(s.current, B.key);

  s = S.settledWithModal(s, B);
  assert.equal(s.entries[1].url, B.url);
  assert.equal(s.entries[0].url, A.url);
});

test("a patched switch and a patched close keep the stack in order", () => {
  let s = S.push(S.start("/pipelines", A), B);

  const switched = S.mounted(S.destroyed(S.markSwitch(s, A.key, 10), B.key, 11), A, "/x", 11);
  assert.deepEqual(keys(switched), [A.key, B.key]);
  assert.equal(switched.current, A.key);

  s = S.markPop(s, B.key, 20);
  s = S.mounted(S.destroyed(s, B.key, 21), A, "/x", 21);
  assert.deepEqual(keys(s), [A.key]);
  assert.equal(s.current, A.key);
  assert.equal(s.popTarget, null);
});

// The Tests page: Execution Details (a viewer modal) and the test editor are
// two modals of one LiveView. Edit Test is a patch: the execution modal's
// strip goes, the editor's mounts. The editor's Close patches back: the
// editor's strip goes, the execution modal's mounts again, still in a
// stack (strip shown) until that one closes too.
test("a viewer modal, an editor patched over it, and the editor's Close back to it", () => {
  const exec = { key: "test-execution:e1", title: "Execution · t", url: "/tests?execution_id=e1" };
  const editor = {
    key: "test:t1",
    title: "Edit · t",
    url: "/tests/t1/edit?return_to=%2Ftests%3Fexecution_id%3De1",
  };

  let s = S.mounted(S.emptyStack(), exec, "/tests", 0);
  s = S.markPush(s, exec.key, 10);
  s = S.destroyed(s, exec.key, 11);
  s = S.mounted(s, editor, "/ignored", 11);
  assert.deepEqual(keys(s), [exec.key, editor.key]);
  assert.equal(s.current, editor.key);
  assert.equal(s.base, "/tests");

  s = S.markPop(s, editor.key, 20);
  s = S.destroyed(s, editor.key, 21);
  s = S.mounted(s, exec, "/tests", 21);
  assert.deepEqual(keys(s), [exec.key]);
  assert.equal(s.current, exec.key);
  assert.equal(S.stacked(s), true);

  // Mounted before the editor's strip is gone: the same stack.
  let t = S.markPush(S.mounted(S.emptyStack(), exec, "/tests", 0), exec.key, 10);
  t = S.mounted(S.destroyed(t, exec.key, 11), editor, "/ignored", 11);
  t = S.markPop(t, editor.key, 20);
  t = S.destroyed(S.mounted(t, exec, "/tests", 21), editor.key, 22);
  assert.deepEqual(keys(t), [exec.key]);
  assert.equal(t.current, exec.key);

  // Its own Close ends the stack.
  s = S.destroyed(S.markPop(s, exec.key, 30), exec.key, 31);
  assert.deepEqual(keys(s), []);
  assert.deepEqual(S.settledWithoutModal(s, 32, "/tests"), { stack: S.emptyStack(), navigate: null });
});

test("sameOriginPath keeps this origin's paths and refuses anything else", () => {
  const o = "http://localhost:4000";
  assert.equal(S.sameOriginPath("/pipelines?a=1#x", o), "/pipelines?a=1#x");
  assert.equal(S.sameOriginPath("https://evil.example/x", o), null);
  assert.equal(S.sameOriginPath("//evil.example/x", o), null);
  assert.equal(S.sameOriginPath("javascript:alert(1)", o), null);
  assert.equal(S.sameOriginPath(null, o), null);
});

test("a lone modal is not pinned; the second pins at the first one's top", () => {
  let s = S.mounted(S.emptyStack(), A, "/pipelines", 0);
  assert.equal(s.top, null);

  // A link out of the lone modal, centred at 312.4px: the next one pins there.
  s = S.markPush(s, A.key, 10, 312.4);
  s = S.destroyed(s, A.key, 20);
  s = S.mounted(s, B, "/ignored", 30);
  assert.equal(s.top, 312);
  assert.equal(S.stacked(s), true);

  // A third modal, switches and closes down to one keep that corner.
  s = S.mounted(S.markPush(s, B.key, 40, 32), C, "/ignored", 50);
  assert.equal(s.top, 312);
  s = S.switchTo(s, A);
  s = S.remove(S.remove(s, C.key, 60), B.key, 70);
  assert.deepEqual(keys(s), [A.key]);
  assert.equal(s.top, 312);

  // It survives a page navigation's round trip through storage.
  assert.equal(S.normalize(JSON.parse(JSON.stringify(s))).top, 312);
});

test("the pin is released when the stack ends", () => {
  let s = S.push(S.markPush(S.start("/p", A), A.key, 0, 200), B);
  assert.equal(s.top, 200);

  assert.equal(S.closeAll(s).stack.top, null);
  assert.equal(S.settledWithoutModal(S.remove(S.remove(s, B.key, 0), A.key, 0), 10_000).stack.top, null);
  assert.equal(S.start("/p", A).top, null);
});

test("a stack of two with no top pins where its modal is now, once", () => {
  // A push with no measured top (a phone, or a modal not reached by a link).
  let s = S.push(S.markPush(S.start("/p", A), A.key, 0), B);
  assert.equal(s.top, null);

  s = S.pinAt(s, 140.6);
  assert.equal(s.top, 141);
  assert.equal(S.pinAt(s, 32).top, 141);

  // A lone modal is never pinned, and junk pins nothing.
  assert.equal(S.pinAt(S.start("/p", A), 140).top, null);
  assert.equal(S.pinAt(S.push(S.start("/p", A), B), Number.NaN).top, null);
});

test("a stored top that is not one reads as none", () => {
  const raw = { ...S.push(S.start("/p", A), B), top: "300px" };
  assert.equal(S.normalize(raw).top, null);
  assert.equal(S.normalize({ ...raw, top: -4 }).top, null);
});

test("an editor in the stack puts its modals at the top of the window", () => {
  const exec = { key: "executions:e1", title: "Executions", url: "/monitor?pipeline_executions=e1" };
  const editor = { key: "pipeline:p1", title: "Edit · p", url: "/pipelines/p1/edit" };
  const run = { key: "test-execution:x1", title: "Execution", url: "/tests?execution_id=x1" };
  assert.equal(S.hasEditor({ ...S.emptyStack(), entries: [exec] }), false);
  assert.equal(S.hasEditor({ ...S.emptyStack(), entries: [exec, run] }), false);
  assert.equal(S.hasEditor({ ...S.emptyStack(), entries: [exec, editor] }), true);
  assert.equal(S.hasEditor({ ...S.emptyStack(), entries: [{ ...editor, key: "test:t1" }] }), true);
});
