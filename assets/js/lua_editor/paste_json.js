// JSON pasted into a YAML editor (a stored schema's text, an API
// definition's document: the textarea's data-paste-json), without
// CodeMirror. The editor sends the pasted text to the server, which turns
// it into YAML with the keys in the JSON's order (a JavaScript object
// would put integer-like keys such as "200" first), and places the answer
// with `pasteEdit`. Run the tests with
// `node --test assets/js/lua_editor/paste_json.test.mjs`.

// Whether a pasted text is JSON worth converting: an object or an array.
export function pastedJson(text) {
  const trimmed = (text || "").trim();
  if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return false;
  try {
    JSON.parse(trimmed);
    return true;
  } catch {
    return false;
  }
}

const indentOf = (line) => /^[ \t]*/.exec(line)[0];

// Every line of `text` but the first indented by `pad`; a blank line
// stays blank.
const padRest = (text, pad) =>
  text
    .split("\n")
    .map((line, i) => (i === 0 || line === "" ? line : pad + line))
    .join("\n");

// The edit that pastes `yaml` over `from`..`to` of `doc`: {from, to,
// insert}. An empty text, or one wholly selected, is replaced. Else, after
// a `key:` on its line the YAML goes on the next lines, indented two past
// the key; where only whitespace comes before the cursor on its line, its
// lines after the first take that line's indentation; anywhere else it
// goes in as it is, its lines after the first indented as the line (past
// the dash on a list item's line). Text
// after the cursor on a line the YAML starts is moved below it.
export function pasteEdit(doc, from, to, yaml) {
  const body = yaml.replace(/\n+$/, "");

  if (doc.trim() === "" || (from === 0 && to === doc.length)) {
    return { from: 0, to: doc.length, insert: body + "\n" };
  }

  const lineStart = doc.lastIndexOf("\n", from - 1) + 1;
  const before = doc.slice(lineStart, from);
  const indent = indentOf(before);

  if (/:[ \t]*$/.test(before) && !/^[ \t]*(?:-[ \t]+)?#/.test(before)) {
    // The key's column: past a list item's dash.
    const dash = /^[ \t]*-[ \t]+/.exec(before);
    const keyCol = dash ? dash[0].length : indent.length;
    const pad = " ".repeat(keyCol + 2);
    const trailing = /[ \t]*$/.exec(before)[0].length;
    const insert = "\n" + pad + padRest(body, pad);
    return { from: from - trailing, to, insert };
  }

  // Text after the selection on its line goes to a line of its own, at
  // the line's indentation, when the YAML came in at the line's start.
  const lineEnd = doc.indexOf("\n", to);
  const after = doc.slice(to, lineEnd < 0 ? doc.length : lineEnd);
  const tail = /^[ \t]*$/.test(before) && after.trim() !== "" ? "\n" + indent : "";
  // After a list item's dash (`  - `, `- - `) the item's content column is
  // past the dashes: the YAML's later lines line up there, or they would
  // leave the item.
  const pad = /^[ \t]*(?:-[ \t]+)+$/.test(before) ? " ".repeat(before.length) : indent;
  return { from, to, insert: padRest(body, pad) + tail };
}
