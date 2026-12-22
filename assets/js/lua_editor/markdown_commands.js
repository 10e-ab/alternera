// The Markdown editor's formatting commands (markdown_editor.js): plain
// functions of an EditorState that return the transaction to dispatch, or
// null when there is nothing to do, so they are tested without a view
// (markdown_commands.test.mjs). Each returns a TransactionSpec for
// `view.dispatch`, or null when it does not apply. They read the text only, not the syntax
// tree: a toolbar button or a key does what its marks say on the line.
import { EditorSelection } from "@codemirror/state";

const WORD = /[\p{L}\p{N}_]/u;

// The word around an empty selection at `pos`, or null outside a word.
function wordAround(doc, pos) {
  const line = doc.lineAt(pos);
  const text = line.text;
  let start = pos - line.from;
  let end = start;
  while (start > 0 && WORD.test(text[start - 1])) start--;
  while (end < text.length && WORD.test(text[end])) end++;
  return start === end ? null : { from: line.from + start, to: line.from + end };
}

// Whether `mark` sits right outside from..to, and for "*" not as the
// inner half of a "**" (bold is not italic), unless it is "***".
function wrappedBy(doc, from, to, mark) {
  const len = mark.length;
  if (from - len < 0 || to + len > doc.length) return false;
  if (doc.sliceString(from - len, from) !== mark || doc.sliceString(to, to + len) !== mark) return false;
  if (mark === "*") {
    const before = doc.sliceString(Math.max(0, from - 3), from);
    const after = doc.sliceString(to, to + 3);
    const doubled = before.endsWith("**") && !before.endsWith("***");
    const doubledAfter = after.startsWith("**") && after !== "***";
    if (doubled || doubledAfter) return false;
  }
  return true;
}

// Bold ("**"), italic ("*") or code ("`") on or off for every selection.
// An empty selection takes the word it is in; outside a word it gets the
// two marks with the caret between them.
export function toggleInline(state, mark) {
  const len = mark.length;
  const spec = state.changeByRange((range) => {
    let { from, to } = range;
    if (from === to) {
      const word = wordAround(state.doc, from);
      if (word) ({ from, to } = word);
    }
    if (wrappedBy(state.doc, from, to, mark)) {
      return {
        changes: [
          { from: from - len, to: from },
          { from: to, to: to + len },
        ],
        range: EditorSelection.range(range.anchor - len, range.head - len),
      };
    }
    const inner = state.doc.sliceString(from, to);
    if (inner.length >= 2 * len && inner.startsWith(mark) && inner.endsWith(mark)) {
      return {
        changes: { from, to, insert: inner.slice(len, inner.length - len) },
        range: EditorSelection.range(from, to - 2 * len),
      };
    }
    if (from === to) {
      return { changes: { from, insert: mark + mark }, range: EditorSelection.cursor(from + len) };
    }
    return {
      changes: [
        { from, insert: mark },
        { from: to, insert: mark },
      ],
      range:
        range.from === range.to
          ? EditorSelection.cursor(range.head + len)
          : EditorSelection.range(from + len, to + len),
    };
  });
  return { ...spec, scrollIntoView: true, userEvent: "input.format" };
}

const PREFIXES = {
  heading: /^#{1,6}[ \t]+/,
  bullet: /^([ \t]*)[-*+][ \t]+/,
  ordered: /^([ \t]*)\d{1,9}[.)][ \t]+/,
  quote: /^>[ \t]?/,
};

// Any block mark a line starts with, which another kind replaces.
const ANY_PREFIX = /^(#{1,6}[ \t]+|>[ \t]?|[ \t]*[-*+][ \t]+|[ \t]*\d{1,9}[.)][ \t]+)/;

// The lines the selection covers; with more than one, blank ones are left.
function selectedLines(state) {
  const seen = new Set();
  const lines = [];
  for (const range of state.selection.ranges) {
    const first = state.doc.lineAt(range.from).number;
    const last = state.doc.lineAt(range.to).number;
    for (let n = first; n <= last; n++) {
      if (seen.has(n)) continue;
      seen.add(n);
      lines.push(state.doc.line(n));
    }
  }
  return lines.length > 1 ? lines.filter((line) => line.text.trim() !== "") : lines;
}

// A heading ("## "), bulleted ("- ") or numbered ("1. ") list, or a quote
// ("> ") on or off for the selected lines: off when every one has it, else
// on, in place of another such mark. A numbered list counts from 1.
export function toggleLinePrefix(state, kind) {
  const pattern = PREFIXES[kind];
  const lines = selectedLines(state);
  if (!pattern || lines.length === 0) return null;
  const allHave = lines.every((line) => pattern.test(line.text));

  const changes = lines.map((line, index) => {
    if (allHave) {
      const match = line.text.match(pattern);
      const keep = kind === "bullet" || kind === "ordered" ? match[1] : "";
      return { from: line.from, to: line.from + match[0].length, insert: keep };
    }
    const existing = line.text.match(ANY_PREFIX);
    const indent = (line.text.match(/^[ \t]*/) || [""])[0];
    const nested = kind === "bullet" || kind === "ordered";
    const mark =
      kind === "heading" ? "## " : kind === "bullet" ? "- " : kind === "ordered" ? `${index + 1}. ` : "> ";
    if (existing) {
      const listIndent = existing[0].match(/^[ \t]*/)[0];
      return { from: line.from, to: line.from + existing[0].length, insert: (nested ? listIndent : "") + mark };
    }
    return { from: line.from + (nested ? indent.length : 0), insert: mark };
  });

  return { changes, scrollIntoView: true, userEvent: "input.format" };
}

const TABLE = "| Column | Column |\n| ------ | ------ |\n|        |        |\n";

// A two-column table at the caret, on lines of its own, with its first
// header cell selected.
export function insertTable(state) {
  const { from, to } = state.selection.main;
  const line = state.doc.lineAt(from);
  const lead = line.text.trim() === "" && line.from === from ? "" : "\n\n";
  const lineAfter = state.doc.lineAt(to);
  const trail = to < lineAfter.to ? "\n" : "";
  const insert = lead + TABLE + trail;
  const start = from + lead.length + 2;
  return {
    changes: { from, to, insert },
    selection: EditorSelection.range(start, start + "Column".length),
    scrollIntoView: true,
    userEvent: "input.format",
  };
}

const LINK = /\[([^\]\n]*)\]\(\s*<?([^)\s>]*)>?\s*\)/g;

// What the link popover edits: the link the caret is in (its whole
// `[text](url)`), else the selected text, else nothing at the caret.
export function linkAt(state) {
  const { from, to } = state.selection.main;
  const line = state.doc.lineAt(from);
  for (const match of line.text.matchAll(LINK)) {
    const start = line.from + match.index;
    const end = start + match[0].length;
    if (from >= start && to <= end) return { from: start, to: end, text: match[1], url: match[2] };
  }
  return { from, to, text: state.sliceDoc(from, to), url: "" };
}

// A target with a space or a parenthesis is written in <…>.
function target(url) {
  const trimmed = url.trim();
  return /[\s()]/.test(trimmed) ? `<${trimmed.replace(/[<>]/g, "")}>` : trimmed;
}

// `[text](url)` in place of from..to (what linkAt gave), the caret after
// it. Text left empty is the address itself; an empty address removes the
// link and leaves its text.
export function applyLink(state, { from, to }, text, url) {
  const label = (text || "").replace(/\n/g, " ");
  const insert = url.trim() === "" ? label : `[${label || url.trim()}](${target(url)})`;
  return {
    changes: { from, to, insert },
    selection: EditorSelection.cursor(from + insert.length),
    scrollIntoView: true,
    userEvent: "input.format",
  };
}

const LIST_LINE = /^([ \t]*)([-*+]|\d{1,9}[.)])([ \t]+)/;

// Tab on a list line: the line moves under the item above it (as deep as
// that item's text starts). Shift-Tab: back to the item above it with less
// indentation, or to the margin. Null on a line that is not in a list, so
// Tab moves the focus on.
export function indentListItem(state, deeper) {
  const lines = selectedLines(state);
  if (lines.length === 0 || !lines.every((line) => LIST_LINE.test(line.text))) return null;

  const changes = [];
  for (const line of lines) {
    const own = line.text.match(LIST_LINE)[1].length;
    let wanted = deeper ? own + 2 : 0;
    for (let n = line.number - 1; n >= 1; n--) {
      const above = state.doc.line(n);
      if (above.text.trim() === "") continue;
      const match = above.text.match(LIST_LINE);
      if (!match) break;
      const indent = match[1].length;
      if (deeper && indent <= own) {
        wanted = indent + match[2].length + match[3].length;
        if (wanted <= own) wanted = own + 2;
        break;
      }
      if (!deeper && indent < own) {
        wanted = indent;
        break;
      }
    }
    if (wanted !== own) changes.push({ from: line.from, to: line.from + own, insert: " ".repeat(wanted) });
  }
  // A line already at the margin: Shift-Tab is still taken, so it does
  // not move the focus back.
  if (changes.length === 0) return deeper ? null : {};
  return { changes, userEvent: deeper ? "input.indent" : "delete.dedent" };
}

// The formats the caret is in, by the names of the syntax nodes around it
// (innermost first): what the toolbar shows as pressed.
const NODE_FORMATS = {
  StrongEmphasis: "bold",
  Emphasis: "italic",
  InlineCode: "code",
  Link: "link",
  BulletList: "bullet",
  OrderedList: "ordered",
  Blockquote: "quote",
  Table: "table",
};

export function formatsOf(nodeNames) {
  const formats = new Set();
  let list = null;
  for (const name of nodeNames) {
    if (/^(ATX|Setext)Heading/.test(name)) formats.add("heading");
    const format = NODE_FORMATS[name];
    if (!format) continue;
    // Only the innermost list counts: a numbered list in a bulleted one is numbered.
    if (format === "bullet" || format === "ordered") {
      if (list) continue;
      list = format;
    }
    formats.add(format);
  }
  return formats;
}
