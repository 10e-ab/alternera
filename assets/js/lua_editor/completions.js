// What the Script step's Lua editor offers as completions, as plain data:
// no CodeMirror imports, so the logic reads (and can be exercised) on its
// own. `luaCompletions(textBefore, fieldTree)` is given the text of the
// line up to the cursor and returns `{from, options}` (`from` an offset
// into that text) or null; lua_editor.js turns it into a CodeMirror
// completion result and skips strings and comments before calling it.
//
// The names are what the sandboxed Luerl state has
// (ReactiveProxy.Plugins.Script.Lua): `io`, `os`, `print`, `load*`,
// `require`, `debug`, `collectgarbage` and `string.dump` are removed, so
// they are not offered.

const fn = (label, detail, info) => ({ label, type: "function", detail, info });
const val = (label, detail, info) => ({ label, type: "variable", detail, info });
const ns = (label, info) => ({ label, type: "namespace", info });
const kw = (label) => ({ label, type: "keyword" });

// The fields of the request and the response a step reads
// (ReactiveProxy.Plugins.Script.Lua).
const MESSAGE = [
  val("headers", "table", "Header values by name, names in lower case."),
  val("body", "string|nil", "The body as a string, or nil when it is not held."),
  val("content_type", "string|nil", "The body's Content-Type header value, or nil."),
];

const MEMBERS = {
  req: [
    ...MESSAGE,
    val("query", "table", "Query parameter values by name; a repeated one joined with \", \"."),
  ],
  res: MESSAGE,
  json: [
    fn("decode", "(s)", "Parses JSON text into Lua tables (objects and arrays keep their kind)."),
    fn("encode", "(v)", "Writes a Lua value as JSON text."),
    val("null", "", "JSON null: a sentinel that is not nil."),
  ],
  xml: [
    fn("decode", "(s)", "Parses XML text into an element tree: name, attrs, children."),
    fn("encode", "(node, opts)", "Writes an element tree as XML text."),
    fn("element", "(name, attrs, children)", "Builds an element."),
    fn("find", "(node, path)", "The first element at path, or nil."),
    fn("findall", "(node, path)", "Every element at path, as an array."),
    fn("text", "(node)", "The text content of an element."),
    fn("attr", "(node, name)", "An attribute's value, or nil."),
    fn("totable", "(node, opts)", "The element as plain tables, for json.encode."),
  ],
  string: [
    fn("byte", "(s, i, j)", "The byte codes of s[i..j]."),
    fn("char", "(...)", "A string of the given byte codes."),
    fn("find", "(s, pattern, init, plain)", "The start and end of the first match."),
    fn("format", "(fmt, ...)", "printf-style formatting."),
    fn("gmatch", "(s, pattern)", "An iterator over every match."),
    fn("gsub", "(s, pattern, repl, n)", "Replaces matches; returns the string and the count."),
    fn("len", "(s)", "The length in bytes."),
    fn("lower", "(s)", "Lower-case copy."),
    fn("match", "(s, pattern, init)", "The captures of the first match."),
    fn("rep", "(s, n, sep)", "s repeated n times."),
    fn("reverse", "(s)", "Reversed copy."),
    fn("sub", "(s, i, j)", "The substring from i to j."),
    fn("upper", "(s)", "Upper-case copy."),
  ],
  table: [
    fn("concat", "(t, sep, i, j)", "Joins the array's strings with sep."),
    fn("insert", "(t, pos, v)", "Inserts v at pos, or appends it."),
    fn("pack", "(...)", "An array of the arguments, with n."),
    fn("remove", "(t, pos)", "Removes and returns the element at pos (default the last)."),
    fn("sort", "(t, comp)", "Sorts the array in place."),
    fn("unpack", "(t, i, j)", "The array's elements as values."),
  ],
  math: [
    fn("abs", "(x)", "Absolute value."),
    fn("ceil", "(x)", "Smallest integer >= x."),
    fn("floor", "(x)", "Largest integer <= x."),
    fn("fmod", "(x, y)", "Remainder of x / y towards zero."),
    val("huge", "", "Infinity."),
    fn("max", "(x, ...)", "The largest argument."),
    val("maxinteger", "", "The largest integer."),
    fn("min", "(x, ...)", "The smallest argument."),
    val("mininteger", "", "The smallest integer."),
    fn("modf", "(x)", "Integral and fractional parts."),
    val("pi", "", "π."),
    fn("random", "(m, n)", "A pseudo-random number."),
    fn("sqrt", "(x)", "Square root."),
    fn("tointeger", "(x)", "x as an integer, or nil."),
    fn("type", "(x)", '"integer", "float" or nil.'),
    fn("exp", "(x)", "e^x."),
    fn("log", "(x, base)", "Logarithm."),
    fn("pow", "(x, y)", "x^y."),
  ],
  utf8: [
    fn("char", "(...)", "A UTF-8 string of the code points."),
    val("charpattern", "", "The pattern of one UTF-8 character."),
    fn("codepoint", "(s, i, j)", "The code points of s[i..j]."),
    fn("codes", "(s)", "An iterator over positions and code points."),
    fn("len", "(s, i, j)", "The number of characters."),
    fn("offset", "(s, n, i)", "The byte position of the n-th character."),
  ],
};

const GLOBALS = [
  ns("req", "The request: headers, query, body, content_type"),
  ns("res", "The response (response steps): headers, body, content_type"),
  val("vars", "table", "The exchange's variables, by name."),
  fn("obj", "(k1, v1, ...)", "A JSON object, keys in argument order; a nil value is null."),
  fn("arr", "(...)", "A JSON array of the arguments."),
  fn("map", "(list, fn)", "An array of fn(element, index); nil results are left out."),
  fn("merge", "(a, b, ...)", "A new object: a's keys in order, then the others'; later values win, objects merged deep."),
  fn("stream", "{ from = \"$.rows\", as = \"rows\" }", "Streams the array at from (a Stream script); read before the body arrives."),
  ns("json", "decode, encode, null"),
  ns("xml", "decode, encode, element, find, findall, text, attr, totable"),
  ns("string", "Lua string functions"),
  ns("table", "Lua table functions"),
  ns("math", "Lua math functions"),
  ns("utf8", "Lua utf8 functions"),
  fn("pairs", "(t)", "Iterates over every key and value."),
  fn("ipairs", "(t)", "Iterates over 1..n."),
  fn("tostring", "(v)", "v as a string."),
  fn("tonumber", "(v, base)", "v as a number, or nil."),
  fn("type", "(v)", "The type name of v."),
  fn("pcall", "(f, ...)", "Calls f; returns false and the error instead of failing."),
  fn("error", "(message)", "Fails the script (and the step) with message."),
  fn("assert", "(v, message)", "Fails with message when v is false or nil."),
  fn("select", "(n, ...)", "The arguments from n on, or their count with '#'."),
  fn("next", "(t, k)", "The key and value after k."),
  fn("unpack", "(t, i, j)", "The array's elements as values."),
  fn("setmetatable", "(t, mt)", "Sets t's metatable."),
  fn("getmetatable", "(t)", "t's metatable."),
  fn("rawget", "(t, k)", "t[k] without metamethods."),
  fn("rawset", "(t, k, v)", "t[k] = v without metamethods."),
  fn("rawequal", "(a, b)", "a == b without metamethods."),
  fn("rawlen", "(v)", "#v without metamethods."),
  ...[
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto",
    "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true",
    "until", "while",
  ].map(kw),
];

// Snippets: `template` in CodeMirror's snippet syntax (${name} fields,
// ${} the final cursor), turned into snippetCompletion by lua_editor.js.
export const SNIPPETS = [
  {
    label: "pairs",
    detail: "loop",
    template: "for ${key}, ${value} in pairs(${t}) do\n\t${}\nend",
  },
  {
    label: "ipairs",
    detail: "loop",
    template: "for ${i}, ${item} in ipairs(${t}) do\n\t${}\nend",
  },
  { label: "if", detail: "… then … end", template: "if ${condition} then\n\t${}\nend" },
  {
    label: "function",
    detail: "… end",
    template: "function ${name}(${params})\n\t${}\nend",
  },
  {
    label: "local input",
    detail: "= json.decode(body)",
    template: "local input = json.decode(body)\n${}",
  },
];

const IDENT = /^[A-Za-z_][A-Za-z0-9_]*$/;

// The tree of the step input's JSON field names from the JSON paths the
// pipeline editor offers (`$.a.b.0.c`, names and positions, never values):
// object keys become children by name, every array position becomes the
// one child "[]", so `input.items[2].` offers what any element had.
export function buildFieldTree(paths) {
  const root = new Map();
  for (const path of paths || []) {
    if (typeof path !== "string" || !path.startsWith("$.")) continue;
    let node = root;
    for (const segment of path.slice(2).split(".")) {
      const key = /^\d+$/.test(segment) ? "[]" : segment;
      if (!node.has(key)) node.set(key, new Map());
      node = node.get(key);
    }
  }
  return root;
}

function fieldOptions(node) {
  const options = [];
  for (const [name, children] of node) {
    if (!IDENT.test(name)) continue;
    const detail = children.has("[]") ? "array" : children.size > 0 ? "object" : "";
    options.push({ label: name, type: "property", detail, info: "Field of the step's input" });
  }
  return options;
}

// `input.a[1].b.` → the node under a/[]/b, or null.
function fieldNode(tree, chain) {
  let node = tree;
  for (const [, name, index] of chain.matchAll(/\.([A-Za-z_][A-Za-z0-9_]*)|\[(\d+)\]/g)) {
    node = node.get(index !== undefined ? "[]" : name);
    if (!node) return null;
  }
  return node;
}

export function luaCompletions(textBefore, fieldTree) {
  // `input.` and deeper: the step input's fields.
  const field = textBefore.match(/(?:^|[^\w.])input((?:\.[A-Za-z_]\w*|\[\d+\])*)\.(\w*)$/);
  if (field) {
    const node = fieldTree && fieldNode(fieldTree, field[1]);
    const options = node ? fieldOptions(node) : [];
    if (options.length === 0) return null;
    return { from: textBefore.length - field[2].length, options };
  }

  // `json.`, `string.` and the like: the table's members.
  const member = textBefore.match(/(?:^|[^\w.])([A-Za-z_]\w*)\.(\w*)$/);
  if (member) {
    const options = MEMBERS[member[1]];
    if (!options) return null;
    return { from: textBefore.length - member[2].length, options };
  }

  // `string.format(...):` style method calls and anything after another
  // dot are left alone.
  if (/[.:]\w*$/.test(textBefore)) return null;

  const word = textBefore.match(/\w*$/)[0];
  return { from: textBefore.length - word.length, options: GLOBALS, snippets: true };
}
