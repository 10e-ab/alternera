import { test } from "node:test";
import assert from "node:assert/strict";

import { fittedSize, pastedFiles, pastedName } from "./assistant_attachments.js";

const file = (name, type) => ({ name, type, size: 10 });

const clipboard = ({ files = [], text = "" }) => ({
  files,
  items: [],
  getData: (type) => (type === "text/plain" ? text : ""),
});

test("a screenshot is attached", () => {
  const shot = file("image.png", "image/png");
  assert.deepEqual(pastedFiles(clipboard({ files: [shot] })), [shot]);
});

test("plain text is pasted as text", () => {
  assert.deepEqual(pastedFiles(clipboard({ text: "hello" })), []);
});

test("a spreadsheet's copy, text beside a picture of it, is pasted as text", () => {
  const picture = file("image.png", "image/png");
  assert.deepEqual(pastedFiles(clipboard({ files: [picture], text: "a\tb\n1\t2" })), []);
});

test("a copied file is attached even when its name comes as text", () => {
  const pdf = file("report.pdf", "application/pdf");
  assert.deepEqual(pastedFiles(clipboard({ files: [pdf], text: "report.pdf" })), [pdf]);

  const png = file("diagram.png", "image/png");
  assert.deepEqual(pastedFiles(clipboard({ files: [png], text: "/Users/me/diagram.png" })), [png]);
});

test("a non-picture file is attached whatever text comes with it", () => {
  const json = file("a.json", "application/json");
  assert.deepEqual(pastedFiles(clipboard({ files: [json], text: "something else" })), [json]);
});

test("files are read from the items when the list is empty", () => {
  const shot = file("image.png", "image/png");
  const data = {
    files: [],
    items: [{ kind: "string" }, { kind: "file", getAsFile: () => shot }],
    getData: () => "",
  };
  assert.deepEqual(pastedFiles(data), [shot]);
});

test("no clipboard data, no files", () => {
  assert.deepEqual(pastedFiles(null), []);
});

test("a pasted screenshot is named by its time; a named file keeps its name", () => {
  const at = new Date(2026, 10, 19, 9, 5, 7);
  assert.equal(pastedName(file("image.png", "image/png"), at), "pasted-090507.png");
  assert.equal(pastedName(file("", "image/jpeg"), at), "pasted-090507.jpg");
  assert.equal(pastedName(file("chart.png", "image/png"), at), "chart.png");
});

test("a large picture is scaled to 1568 on its long side; a small one is not", () => {
  assert.deepEqual(fittedSize(3136, 1000), { width: 1568, height: 500 });
  assert.deepEqual(fittedSize(1000, 3136), { width: 500, height: 1568 });
  assert.deepEqual(fittedSize(800, 600), { width: 800, height: 600 });
});
