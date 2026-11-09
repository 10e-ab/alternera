// After StyLua (assets/js/lua_format_worker.js): the arguments of an
// `obj(...)` call it spread over lines put back in pairs, a key and its
// value on one line, as the Script step's starters write them:
//
//   obj(                         obj(
//     "id",                        "id", input.id,
//     input.id,           →        "units", obj(
//     "units",                       "time", u.time,
//     obj(                         ),
//       "time",                  )
//       u.time,
//     ),
//   )
//
// It reads StyLua's own layout, not Lua: a call broken over lines ends its
// line with `obj(`, its arguments start one indent deeper (two spaces) and
// it closes with `)` at its own indent. A key is an argument that is one
// short-string literal on its line; its value's first line joins it. A
// comment between the two keeps them apart. Lines are only ever joined, so
// a source with a long string or long comment (`[[`, `[==[`), whose lines
// must stay as they are, is left alone.

const KEY = /^\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'),$/;
const CONTINUES = /^\s*(end|until|[)}\]])/;

function indentOf(line) {
  return line.length - line.trimStart().length;
}

export function pairObjArgs(text) {
  if (/\[=*\[/.test(text)) return text;

  const lines = text.split("\n");
  const joinNext = new Set();

  lines.forEach((line, open) => {
    if (!/\bobj\($/.test(line)) return;

    const indent = indentOf(line);
    const argIndent = indent + 2;
    // The first line of each argument, null for a comment between them.
    const starts = [];

    for (let j = open + 1; j < lines.length; j++) {
      const current = lines[j];
      if (current.trim() === "") continue;
      const at = indentOf(current);
      if (at <= indent) break;
      if (at !== argIndent || CONTINUES.test(current)) continue;
      starts.push(current.trimStart().startsWith("--") ? null : j);
    }

    const args = starts.filter((j) => j !== null);
    for (let k = 0; k + 1 < args.length; k += 2) {
      const key = args[k];
      if (KEY.test(lines[key]) && args[k + 1] === key + 1) joinNext.add(key);
    }
  });

  const out = [];
  for (let i = 0; i < lines.length; i++) {
    if (joinNext.has(i)) {
      out.push(lines[i] + " " + lines[i + 1].trimStart());
      i++;
    } else {
      out.push(lines[i]);
    }
  }
  return out.join("\n");
}
