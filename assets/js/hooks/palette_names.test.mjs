// Tests for how the command palette tells apart entries of one label
// (palette_names.js). Run with Node's own runner:
// `node --test assets/js/hooks/palette_names.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";

import { entrySuffixes } from "./palette_names.js";

test("names each entry by the innermost name around it", () => {
  assert.deepEqual(entrySuffixes([["Content-Type"], ["Accept"]]), [
    " — Content-Type",
    " — Accept",
  ]);
});

test("adds the names further out while the inner one is shared", () => {
  // The Mode radio group of two Script steps.
  assert.deepEqual(
    entrySuffixes([
      ["Mode", "inbound-check"],
      ["Mode", "outbound-check"],
    ]),
    [" — Mode, inbound-check", " — Mode, outbound-check"],
  );
});

test("an entry already told apart keeps its short name", () => {
  assert.deepEqual(
    entrySuffixes([
      ["Mode", "a"],
      ["Mode", "b"],
      ["Other"],
    ]),
    [" — Mode, a", " — Mode, b", " — Other"],
  );
});

test("numbers the entries whose names stay shared, per name", () => {
  // Two trusted roots named GlobalSign beside one of another name.
  assert.deepEqual(entrySuffixes([["GlobalSign"], ["Entrust"], ["GlobalSign"]]), [
    " — GlobalSign (1)",
    " — Entrust",
    " — GlobalSign (2)",
  ]);
});

test("numbers entries with no name", () => {
  assert.deepEqual(entrySuffixes([[], []]), [" (1)", " (2)"]);
});

test("the one nameless entry beside named ones keeps its plain label", () => {
  // A section's Add step beside the Add step of each of its branches.
  assert.deepEqual(entrySuffixes([[], ["route, branch 1"], ["route, branch 2"]]), [
    "",
    " — route, branch 1",
    " — route, branch 2",
  ]);
});
