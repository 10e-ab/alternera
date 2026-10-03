// Re-indents JSON text without rebuilding it from parsed values.
//
// JSON.stringify(JSON.parse(text), null, 2) is not a formatter: it serialises
// JavaScript values, so `18.0` comes back as `18`, `1e3` as `1000`, integers
// above 2^53 are rounded, duplicate keys collapse, integer-like keys are
// reordered and string escapes are rewritten. A mock serves what the editor
// saves, so each of those would change the response on the wire.
//
// This walks the text instead and changes only the whitespace between tokens;
// every string, number and literal is copied through verbatim. The layout
// matches JSON.stringify's (one member per line, `{}` and `[]` for empty
// containers). The text must already be valid JSON — the caller checks with
// JSON.parse — so nothing here validates.

const isWhitespace = (ch) =>
  ch === " " || ch === "\t" || ch === "\n" || ch === "\r";

const isScalarEnd = (ch) =>
  ch === "," || ch === "}" || ch === "]" || ch === ":" || isWhitespace(ch);

export const reindentJson = (text, indentUnit = "  ") => {
  const length = text.length;
  let out = "";
  let depth = 0;
  let i = 0;

  const newline = () => "\n" + indentUnit.repeat(depth);

  while (i < length) {
    const ch = text[i];

    if (isWhitespace(ch)) {
      i++;
    } else if (ch === '"') {
      let end = i + 1;
      while (text[end] !== '"') end += text[end] === "\\" ? 2 : 1;

      out += text.slice(i, end + 1);
      i = end + 1;
    } else if (ch === "{" || ch === "[") {
      let next = i + 1;
      while (isWhitespace(text[next])) next++;

      if (text[next] === "}" || text[next] === "]") {
        out += ch + text[next];
        i = next + 1;
      } else {
        depth++;
        out += ch + newline();
        i++;
      }
    } else if (ch === "}" || ch === "]") {
      depth--;
      out += newline() + ch;
      i++;
    } else if (ch === ",") {
      out += "," + newline();
      i++;
    } else if (ch === ":") {
      out += ": ";
      i++;
    } else {
      // A number or true/false/null.
      let end = i + 1;
      while (end < length && !isScalarEnd(text[end])) end++;

      out += text.slice(i, end);
      i = end;
    }
  }

  return out;
};
