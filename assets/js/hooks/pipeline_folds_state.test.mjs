// Tests for the pipeline editor's remembered folds. No test runner in
// assets/: run with Node's own,
// `node --test assets/js/hooks/pipeline_folds_state.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as S from "./pipeline_folds_state.js";

test("one key per pipeline", () => {
  assert.equal(S.storageKey("p1"), "alternera-pipeline-folds:p1");
});

test("nothing, junk and a wrong shape read as nothing remembered", () => {
  assert.deepEqual(S.parse(null), S.empty());
  assert.deepEqual(S.parse("{not json"), S.empty());
  assert.deepEqual(S.parse("[1,2]"), S.empty());
  assert.deepEqual(
    S.parse(JSON.stringify({ cards: { a: "yes", b: true }, toggles: { "a|meta:0": 1 } })),
    { cards: { b: true }, parts: {}, toggles: {} },
  );
});

test("a stored state comes back as it was", () => {
  const state = {
    cards: { auth: true },
    parts: { "route#branch:1": true },
    toggles: { "auth|configuration:0": "closed", "auth|meta:0": "open" },
  };
  assert.deepEqual(S.parse(S.serialize(state)), state);
});

test("an empty state is not stored", () => {
  assert.equal(S.serialize(S.empty()), null);
});

test("the server's folds are kept, its opens dropped", () => {
  let state = S.applyServerFolds(S.empty(), {
    cards: { a: true, b: true },
    parts: { "c#catch:0": true },
  });
  assert.deepEqual(S.restorePayload(state), { cards: ["a", "b"], parts: ["c#catch:0"] });

  state = S.applyServerFolds(state, { cards: { a: false }, parts: { "c#catch:0": false } });
  assert.deepEqual(S.restorePayload(state), { cards: ["b"], parts: [] });
});

test("a junk push changes nothing", () => {
  const state = S.applyServerFolds(S.empty(), { cards: { a: true } });
  assert.deepEqual(S.applyServerFolds(state, null), state);
  assert.deepEqual(S.applyServerFolds(state, { cards: [1] }), state);
});

test("a toggle is keyed by its card's step id, kind and place", () => {
  assert.equal(S.toggleKey("auth", "meta", 1), "auth|meta:1");
  assert.equal(S.toggleKey(undefined, "meta", 0), null);
  assert.equal(S.toggleKey("", "meta", 0), null);
});

test("a toggle at its kind's default is forgotten", () => {
  let state = S.recordToggle(S.empty(), "a|configuration:0", "configuration", false);
  assert.equal(S.wantedOpen(state, "a|configuration:0"), false);
  state = S.recordToggle(state, "a|configuration:0", "configuration", true);
  assert.equal(S.wantedOpen(state, "a|configuration:0"), null);

  state = S.recordToggle(state, "a|meta:0", "meta", true);
  assert.equal(S.wantedOpen(state, "a|meta:0"), true);
  state = S.recordToggle(state, "a|advanced:0", "advanced", false);
  assert.equal(S.wantedOpen(state, "a|advanced:0"), null);
  assert.equal(S.wantedOpen(state, null), null);
});
