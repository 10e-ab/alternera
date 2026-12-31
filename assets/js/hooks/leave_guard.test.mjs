// Tests for when an item's page asks before it is left. No test runner in
// assets/: run with Node's own, `node --test assets/js/hooks/leave_guard.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import LeaveGuard, { heldBack, leaves } from "./leave_guard.js";

const base = "http://localhost/clients/1?tenant_id=2";

test("only a patch of the page's own query stays", () => {
  assert.equal(leaves("/monitor", "/clients/1", base), true);
  assert.equal(leaves("http://localhost/clients/2", "/clients/1", base), true);
  assert.equal(leaves("/clients/2", "/clients/1", base, true), true);
  assert.equal(leaves("/clients/1?view=history", "/clients/1?tenant_id=2", base, true), false);
  assert.equal(leaves("/tests/new?type=spy", "/tests/new?type=mock", base), true);
});

test("a navigation is held back only while the guard is drawn, and the page is told", () => {
  globalThis.window = Object.assign(new EventTarget(), { location: { href: base } });
  const pushed = [];
  const hook = Object.assign(Object.create(LeaveGuard), {
    el: { dataset: { path: "/clients/1" } },
    pushEvent: (name, payload) => pushed.push([name, payload]),
  });
  const navigate = (href, patch = false) => {
    const event = new Event("phx:before-navigate", { cancelable: true });
    event.detail = { href, patch };
    return window.dispatchEvent(event);
  };

  assert.equal(heldBack("/monitor"), false);
  hook.mounted();
  assert.equal(navigate("/monitor"), false);
  assert.deepEqual(pushed, [["leave_page", { href: "http://localhost/monitor" }]]);
  assert.equal(navigate("/clients/1?a=b", true), true);
  hook.destroyed();
  assert.equal(navigate("/monitor"), true);
  assert.equal(pushed.length, 1);
});
