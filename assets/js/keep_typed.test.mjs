// `node --test assets/js/keep_typed.test.mjs`
import { test } from "node:test";
import assert from "node:assert/strict";
import { keepTyped } from "./keep_typed.js";

const form = (keeps) => ({ hasAttribute: () => keeps });
const input = (value, defaultValue, keeps = true) => ({ tagName: "INPUT", type: "text", value, defaultValue, form: form(keeps) });

test("what is typed stays when the server's value is the same", () => {
  const to = input("", "");
  keepTyped(input("4 hours", ""), to);
  assert.equal(to.value, "4 hours");
});

test("a value the server changed wins, and so does any form without the mark", () => {
  const changed = input("8 hours", "8 hours");
  keepTyped(input("4 hours", ""), changed);
  assert.equal(changed.value, "8 hours");

  const plain = input("", "", false);
  keepTyped(input("4 hours", "", false), plain);
  assert.equal(plain.value, "");
});

test("a picked option stays through several patches", () => {
  const option = (value, defaultSelected, selected) => ({
    value,
    defaultSelected,
    selected,
    toggleAttribute(_name, on) {
      this.defaultSelected = on;
    },
  });
  const select = (options) => ({
    tagName: "SELECT",
    form: form(true),
    options,
    get selectedOptions() {
      return options.filter((o) => o.selected);
    },
  });
  const from = select([option("a", true, false), option("b", false, true)]);
  for (let i = 0; i < 2; i++) {
    const to = select([option("a", true, true), option("b", false, false)]);
    keepTyped(from, to);
    assert.deepEqual(to.options.map((o) => o.defaultSelected), [false, true]);
    from.options.forEach((o, n) => (o.defaultSelected = to.options[n].defaultSelected));
  }
});

test("a field the form was sent from is emptied by a new round", () => {
  const round = (value, typedRound) => ({ ...input(value, ""), dataset: { typedRound } });
  const same = round("", "0");
  keepTyped(round("Ask for a tenant", "0"), same);
  assert.equal(same.value, "Ask for a tenant");

  const next = round("", "1");
  keepTyped(round("Ask for a tenant", "0"), next);
  assert.equal(next.value, "");
});
