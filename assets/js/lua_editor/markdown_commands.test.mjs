// Tests for the Markdown editor's commands (markdown_commands.js). Run
// with Node's own runner: `node --test assets/js/lua_editor/markdown_commands.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { EditorState, EditorSelection } from "@codemirror/state";
import {
  toggleInline,
  toggleLinePrefix,
  insertTable,
  linkAt,
  applyLink,
  indentListItem,
  formatsOf,
} from "./markdown_commands.js";

// "a|b" puts the caret at |, "a[b]c" selects b.
function state(marked) {
  const caret = marked.indexOf("|");
  if (caret >= 0) {
    return EditorState.create({
      doc: marked.replace("|", ""),
      selection: EditorSelection.cursor(caret),
      extensions: EditorState.allowMultipleSelections.of(true),
    });
  }
  const from = marked.indexOf("[");
  const to = marked.indexOf("]") - 1;
  return EditorState.create({
    doc: marked.replace("[", "").replace("]", ""),
    selection: EditorSelection.range(from, to),
  });
}

// The text after the spec, with the selection marked as in state().
function apply(st, spec) {
  assert.ok(spec, "the command applies");
  const next = st.update(spec).state;
  const { from, to } = next.selection.main;
  const doc = next.doc.toString();
  return from === to ? doc.slice(0, from) + "|" + doc.slice(from) : doc.slice(0, from) + "[" + doc.slice(from, to) + "]" + doc.slice(to);
}

test("bold wraps the selection and unwraps it again", () => {
  const st = state("a [word] b");
  const bold = apply(st, toggleInline(st, "**"));
  assert.equal(bold, "a **[word]** b");
  const back = state("a **[word]** b");
  assert.equal(apply(back, toggleInline(back, "**")), "a [word] b");
});

test("a caret in a word takes the word; outside one, the marks go around it", () => {
  const inWord = state("one tw|o three");
  assert.equal(apply(inWord, toggleInline(inWord, "*")), "one *tw|o* three");
  const alone = state("one |");
  assert.equal(apply(alone, toggleInline(alone, "`")), "one `|`");
});

test("selected text with its own marks loses them", () => {
  const st = state("[**word**]");
  assert.equal(apply(st, toggleInline(st, "**")), "[word]");
});

test("italic is not taken for the inner half of bold", () => {
  const st = state("**[word]**");
  assert.equal(apply(st, toggleInline(st, "*")), "***[word]***");
  const both = state("***[word]***");
  assert.equal(apply(both, toggleInline(both, "*")), "**[word]**");
});

test("a list mark goes on every selected line and off again", () => {
  const st = state("[one\ntwo]");
  const bulleted = st.update(toggleLinePrefix(st, "bullet")).state;
  assert.equal(bulleted.doc.toString(), "- one\n- two");
  const off = bulleted.update(toggleLinePrefix(bulleted, "bullet")).state;
  assert.equal(off.doc.toString(), "one\ntwo");
});

test("a numbered list counts from one and replaces bullets, blank lines left", () => {
  const st = state("[- one\n\n- two]");
  const numbered = st.update(toggleLinePrefix(st, "ordered")).state;
  assert.equal(numbered.doc.toString(), "1. one\n\n2. two");
});

test("a heading replaces a quote, and a heading line loses it", () => {
  const st = state("> Title|");
  assert.equal(st.update(toggleLinePrefix(st, "heading")).state.doc.toString(), "## Title");
  const heading = state("### Title|");
  assert.equal(heading.update(toggleLinePrefix(heading, "heading")).state.doc.toString(), "Title");
});

test("a nested list item keeps its indentation when it changes kind", () => {
  const st = state("- a\n  - b|");
  assert.equal(st.update(toggleLinePrefix(st, "ordered")).state.doc.toString(), "- a\n  1. b");
});

test("a table goes on lines of its own with its first header cell selected", () => {
  const empty = state("|");
  assert.equal(apply(empty, insertTable(empty)), "| [Column] | Column |\n| ------ | ------ |\n|        |        |\n");
  const after = state("Text|");
  assert.match(apply(after, insertTable(after)), /^Text\n\n\| \[Column\] \|/);
});

test("the link popover edits the link the caret is in, else the selection", () => {
  const inLink = state("see [the page](https://a.test/x|) now");
  assert.deepEqual(linkAt(inLink), { from: 4, to: 32, text: "the page", url: "https://a.test/x" });
  const selected = state("see [words] now");
  assert.deepEqual(linkAt(selected), { from: 4, to: 9, text: "words", url: "" });
});

test("a link is written in place, its target in <…> when it needs it", () => {
  const st = state("see [words] now");
  const range = linkAt(st);
  assert.equal(apply(st, applyLink(st, range, "words", "/systems/a")), "see [words](/systems/a)| now");
  assert.equal(apply(st, applyLink(st, range, "words", "https://a.test/a b")), "see [words](<https://a.test/a b>)| now");
  assert.equal(apply(st, applyLink(st, range, "", "https://a.test")), "see [https://a.test](https://a.test)| now");
});

test("an empty address takes the link away and keeps its text", () => {
  const st = state("see [the page](https://a.test|) now");
  assert.equal(apply(st, applyLink(st, linkAt(st), "the page", "")), "see the page| now");
});

test("Tab moves a list item under the one above, Shift-Tab back", () => {
  const st = state("- one\n- two|");
  const deeper = st.update(indentListItem(st, true)).state;
  assert.equal(deeper.doc.toString(), "- one\n  - two");
  const back = deeper.update(indentListItem(deeper, false)).state;
  assert.equal(back.doc.toString(), "- one\n- two");
  const numbered = state("1. one\n1. two|");
  assert.equal(numbered.update(indentListItem(numbered, true)).state.doc.toString(), "1. one\n   1. two");
});

test("Tab outside a list is not taken, so the focus moves on", () => {
  const st = state("plain|");
  assert.equal(indentListItem(st, true), null);
});

test("the pressed formats come from the nodes around the caret, the innermost list only", () => {
  assert.deepEqual([...formatsOf(["StrongEmphasis", "Paragraph", "ListItem", "OrderedList", "ListItem", "BulletList"])].sort(), [
    "bold",
    "ordered",
  ]);
  assert.deepEqual([...formatsOf(["ATXHeading2"])], ["heading"]);
  assert.deepEqual([...formatsOf(["Paragraph", "Document"])], []);
});
