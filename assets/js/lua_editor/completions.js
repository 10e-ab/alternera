// What the Script step's Lua editor offers as completions, as plain data:
// no CodeMirror imports, so the logic reads (and can be exercised) on its
// own. `luaCompletions(textBefore, fieldTree)` is given the text of the
// line up to the cursor and returns `{from, options}` (`from` an offset
// into that text) or null; lua_editor.js turns it into a CodeMirror
// completion result and skips strings and comments before calling it.
//
// The names are what the sandboxed Luerl state has
// (AlterneraProxy.Plugins.Script.Lua): `io`, `print`, `load*`,
// `require`, `debug`, `collectgarbage` and `string.dump` are removed, so
// they are not offered, and `os` has only its date functions
// (AlterneraProxy.Plugins.Script.LuaOs).

const fn = (label, detail, info) => ({ label, type: "function", detail, info });
const val = (label, detail, info) => ({ label, type: "variable", detail, info });
const ns = (label, info) => ({ label, type: "namespace", info });
const kw = (label) => ({ label, type: "keyword" });

// The fields of the request and the response a step reads
// (AlterneraProxy.Plugins.Script.Lua).
const MESSAGE = [
  val("headers", "table", "Header values by name, names in lower case."),
  val("body", "string|nil", "The body as a string, or nil when it is not held."),
  val("content_type", "string|nil", "The body's Content-Type header value, or nil."),
];

const MEMBERS = {
  req: [
    ...MESSAGE,
    val("query", "table", "Query parameter values by name; a repeated one joined with \", \"."),
    val("path", "string", "The path, without the query, as ${path} gives it at this step."),
    val("method", "string", "The request method, as ${method}."),
    val("request_id", "string", "The exchange's request id, as ${request_id}."),
    val("timestamp", "number", "Unix seconds when the script started, as ${timestamp}."),
    val("client_ip", "string", "The client's address, as ${client_ip}."),
    val("allowed_methods", "table", "The methods of the pipelines matching this request but for their method condition, as ${allowed_methods}; empty when none (answer 405 with Allow, else 404)."),
    val("path_params", "table", "The values a template path condition (/orders/{id}) matched, by name; empty without one."),
  ],
  res: MESSAGE,
  time: [
    fn("add", "(t, seconds)", "t moved by seconds: ISO 8601 text gives ISO text back, a Unix number a number."),
  ],
  os: [
    fn("date", "(format, t)", "Unix seconds t (default now) as text by a strftime format, in UTC: os.date(\"%Y-%m-%d\", t) is \"2026-11-08\"; \"*t\" gives a table of year, month, day, hour, min, sec, wday, yday."),
    fn("time", "(table)", "Unix seconds now, or of a table of year, month, day (hour 12, min and sec 0 by default), read as UTC."),
    fn("difftime", "(t2, t1)", "t2 - t1 in seconds, a float."),
    fn("clock", "()", "Seconds as a float, for timing: subtract two readings."),
  ],
  random: [
    fn("int", "(min, max)", "A random integer in min..max, both included."),
    fn("pick", "(list)", "A random element of a non-empty array."),
    fn("string", "(n, alphabet)", "n random characters, letters and digits unless alphabet is given."),
    fn("seed", "(v)", "Seeds random.* and uuid() from v (text or a number): the same v gives the same values."),
  ],
  json: [
    fn("decode", "(s)", "Parses JSON text into Lua tables (objects and arrays keep their kind)."),
    fn("encode", "(v, opts)", "Writes a Lua value as JSON text; opts { omit_nulls = \"none\" | \"objects\" | \"arrays\" | \"all\", omit_empty = true } leave nulls and empty values out."),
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
  ns("req", "The request: headers, query, body, content_type, path, method, request_id, timestamp, client_ip"),
  ns("res", "The response (response steps): headers, body, content_type"),
  val("vars", "table", "The exchange's variables, by name."),
  fn("obj", "(k1, v1, ...)", "A JSON object, keys in argument order; a nil value is null."),
  fn("arr", "(...)", "A JSON array of the arguments."),
  fn("map", "(list, fn)", "An array of fn(element, index); nil results are left out."),
  fn("blank", "(v)", "true for nil, json.null and a string that is empty or only whitespace."),
  fn("omit_blank", "(v)", "v, or for a blank v a value obj and arr leave out: obj(\"pushed\", omit_blank(b.pushed)) writes the key only when it has a value."),
  fn("merge", "(a, b, ...)", "A new object: a's keys in order, then the others'; later values win, objects merged deep."),
  fn("now", "(format)", "The time now: \"2026-10-23T18:50:03Z\" (UTC, whole seconds), or with \"ms\" / \"unix\" Unix milliseconds / seconds."),
  fn("uuid", "()", "A random UUID (version 4)."),
  ns("time", "add"),
  ns("random", "int, pick, string, seed"),
  ns("os", "date, time, difftime, clock (UTC)"),
  fn("stream", "{ from = \"$.rows\", as = \"rows\", omit_nulls = \"none\", omit_empty = false }", "Streams the array at from (a Stream script); read before the body arrives. omit_nulls: none, objects, arrays, all."),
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

// A mock's response script (AlterneraProxy.Testing.MockScript): `res` is
// the stored response, with its status; a pipeline's `vars`, its
// `req.allowed_methods` and the Stream script's `stream` line are not there.
const MOCK_MEMBERS = {
  ...MEMBERS,
  req: MEMBERS.req.filter((o) => o.label !== "allowed_methods"),
  res: [
    val("status", "number", "The stored status code."),
    ...MESSAGE,
  ],
};

const MOCK_GLOBALS = [
  ns("req", "The request the mock answers: headers, query, body, content_type, path, path_params, method, request_id, timestamp, client_ip"),
  ns("res", "The stored response: status, headers, body, content_type"),
  ...GLOBALS.filter((o) => !["req", "res", "vars", "stream"].includes(o.label)),
];

// The keys of the response table a mock script returns.
const RESPONSE_KEYS = [
  val("status", "= 200", "The status code, 200..599. Left out, the stored status is sent. A 204, 205 or 304 is sent without a body."),
  val("headers", "= {}", "Header names to values, set over the stored headers (a Content-Type here wins)."),
  val("body", "= json.encode(...)", "The body, always a string: json.encode(...) for JSON. Left out, the stored body is sent."),
  val("delay", "= 0", "Milliseconds to wait before answering, 0..60000, in place of the stored Response Delay."),
];

const CONTEXTS = {
  step: { members: MEMBERS, globals: GLOBALS },
  mock: { members: MOCK_MEMBERS, globals: MOCK_GLOBALS },
};

// Inside the table of the last `return {` in `docBefore` (the document up
// to the cursor), at its own level: the text after its `{`, or null.
// Strings and comments are skipped, so a brace in them does not count.
function returnTable(docBefore) {
  const start = docBefore.search(/\breturn\s*\{(?![\s\S]*\breturn\s*\{)/);
  if (start < 0) return null;
  const open = docBefore.indexOf("{", start);
  let depth = 0;
  let inside = "";
  for (let i = open; i < docBefore.length; i++) {
    const c = docBefore[i];
    if (c === "-" && docBefore[i + 1] === "-") {
      const end = docBefore.indexOf("\n", i);
      if (end < 0) return null;
      i = end;
      if (depth === 1) inside += "\n";
      continue;
    }
    if (c === '"' || c === "'") {
      let j = i + 1;
      while (j < docBefore.length && docBefore[j] !== c) j += docBefore[j] === "\\" ? 2 : 1;
      if (j >= docBefore.length) return null;
      if (depth === 1) inside += docBefore.slice(i, j + 1);
      i = j;
      continue;
    }
    if (c === "{" || c === "(") depth++;
    else if (c === "}" || c === ")") depth--;
    if (depth <= 0) return null;
    if (depth === 1 && i > open) inside += c;
  }
  return depth === 1 ? inside : null;
}

// A key position in the response table: at a line's start, or after its
// `{` or a `,`. Keys already written are not offered again.
function responseKeyCompletions(textBefore, docBefore) {
  const inside = docBefore && returnTable(docBefore);
  if (inside === null || inside === undefined) return null;
  const key = textBefore.match(/(?:^|[{,])\s*(\w*)$/);
  if (!key) return null;
  const written = new Set([...inside.matchAll(/(\w+)\s*=/g)].map((m) => m[1]));
  const options = RESPONSE_KEYS.filter((o) => !written.has(o.label));
  if (options.length === 0) return null;
  return { from: textBefore.length - key[1].length, options, eager: true };
}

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

// The options of `json.encode(v, opts)` and the `stream { … }` line
// (AlterneraProxy.Plugins.Script.Omit), and the stream line's own keys
// (AlterneraProxy.Plugins.Script.Settings).
const OMIT_NULLS = [
  val("none", "omit_nulls", "Keeps every null (the default)."),
  val("objects", "omit_nulls", "Leaves out object keys whose value is null."),
  val("arrays", "omit_nulls", "Leaves out array elements that are null."),
  val("all", "omit_nulls", "Leaves out nulls in objects and in arrays."),
];

const BOOLEANS = [kw("true"), kw("false")];

const OMIT_KEYS = [
  val("omit_nulls", "= \"none\"", "none, objects, arrays or all: where nulls are left out."),
  val("omit_empty", "= false", "true leaves out empty objects and arrays (never strings), innermost first."),
];

const STREAM_KEYS = [
  val("from", "= \"$.rows\"", "The array's path: object keys only; \"$\" or absent is the body itself."),
  val("as", "= \"rows\"", "The name the array is sent under; \"$\" sends the array alone."),
  ...OMIT_KEYS,
];

// The `from` values the field tree knows: paths of object keys ending at
// an array, `$.rows` or `$.data.items` (never a path through an array).
function arrayPaths(node, prefix = "$", out = []) {
  for (const [name, children] of node) {
    if (name === "[]" || !IDENT.test(name)) continue;
    const path = `${prefix}.${name}`;
    if (children.has("[]")) out.push({ label: path, type: "property", detail: "array", info: "Array in the step's input" });
    arrayPaths(children, path, out);
  }
  return out;
}

// The options table the text before the cursor is inside: the `stream {`
// line's (`kind` "stream") or `json.encode(v, {`'s ("encode"; a first
// argument may hold tables of its own, one level deep), with `inside` the
// text after its `{`. Null anywhere else.
function optionTable(textBefore) {
  const stream = textBefore.match(/^\s*stream\s*\{([^}]*)$/);
  if (stream) return { kind: "stream", inside: stream[1] };
  const encode = textBefore.match(/\bjson\.encode\s*\((?:[^{}]|\{[^{}]*\})*,\s*\{([^}]*)$/);
  if (encode) return { kind: "encode", inside: encode[1] };
  return null;
}

// A key position inside an options table: right after `{` or `,`. The
// keys already written are not offered again.
function tableKeyCompletions(textBefore, table) {
  const key = table.inside.match(/(?:^|,)\s*(\w*)$/);
  if (!key) return null;
  const written = new Set([...table.inside.matchAll(/(\w+)\s*=/g)].map((m) => m[1]));
  const keys = table.kind === "stream" ? STREAM_KEYS : OMIT_KEYS;
  const options = keys.filter((o) => !written.has(o.label));
  if (options.length === 0) return null;
  return { from: textBefore.length - key[1].length, options, eager: true };
}

// A value position inside an options table: `omit_nulls = "`,
// `omit_empty = `, and on the stream line `from = "`. The quoted ones
// complete inside the string.
function valueCompletions(textBefore, table, fieldTree) {
  const nulls = table.inside.match(/\bomit_nulls\s*=\s*"(\w*)$/);
  if (nulls) return { from: textBefore.length - nulls[1].length, options: OMIT_NULLS, eager: true };

  const from = table.kind === "stream" && table.inside.match(/\bfrom\s*=\s*"([\w$.]*)$/);
  if (from) {
    const options = fieldTree ? arrayPaths(fieldTree) : [];
    if (options.length === 0) return null;
    return { from: textBefore.length - from[1].length, options, validFor: /^[\w$.]*$/, eager: true };
  }

  const empty = table.inside.match(/\bomit_empty\s*=\s*(\w*)$/);
  if (empty) return { from: textBefore.length - empty[1].length, options: BOOLEANS, eager: true };

  return null;
}

// `inString` is whether the cursor is inside a string literal: only the
// option values that are strings complete there. A result may carry
// `validFor` (the default is a word) and `eager`, which opens the popup on
// an empty word: after `{`, `,`, `= ` or an opening quote.
//
// `context` is "step" (a pipeline's Script step, the default) or "mock" (a
// mock's response script), with `docBefore` the document up to the cursor,
// which the mock's response table keys need.
export function luaCompletions(textBefore, fieldTree, inString = false, context = "step", docBefore = "") {
  const { members, globals } = CONTEXTS[context] || CONTEXTS.step;
  const table = optionTable(textBefore);
  const value = table && valueCompletions(textBefore, table, fieldTree);
  if (value) return value;
  if (inString) return null;

  const tableKey = table && tableKeyCompletions(textBefore, table);
  if (tableKey) return tableKey;

  const responseKey = context === "mock" && !table && responseKeyCompletions(textBefore, docBefore);
  if (responseKey) return responseKey;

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
    const options = members[member[1]];
    if (!options) return null;
    return { from: textBefore.length - member[2].length, options };
  }

  // `string.format(...):` style method calls and anything after another
  // dot are left alone.
  if (/[.:]\w*$/.test(textBefore)) return null;

  const word = textBefore.match(/\w*$/)[0];
  return { from: textBefore.length - word.length, options: globals, snippets: true };
}

// The Stream hooks a script defines (AlterneraProxy.Plugins.Script), shown
// on hover over their name after `function`.
const HOOKS = {
  each: fn("each", "(item)", "Called with every element of the streamed array as it arrives, decoded; returns its replacement, encoded for you. nil leaves the element out."),
  head: fn("head", "(h)", "Called once with the keys before the array; returns what goes out in their place. Absent, or nil, leaves those keys out."),
  tail: fn("tail", "(t, stats, h)", "Called once with the keys after the array, stats.records and stats.dropped, and head's keys; returns what goes out in their place. Absent, or nil, leaves those keys out."),
};

const byLabel = (options) =>
  new Map(options.filter((o) => o.type !== "keyword").map((o) => [o.label, o]));

const memberDocs = (members) =>
  Object.fromEntries(Object.entries(members).map(([name, options]) => [name, byLabel(options)]));

const DOCS = {
  step: { globals: byLabel(GLOBALS), members: memberDocs(MEMBERS) },
  mock: { globals: byLabel(MOCK_GLOBALS), members: memberDocs(MOCK_MEMBERS) },
};
const RESPONSE_KEY_DOCS = byLabel(RESPONSE_KEYS);
const STREAM_KEY_DOCS = byLabel(STREAM_KEYS);
const OMIT_KEY_DOCS = byLabel(OMIT_KEYS);

// The doc for the name under column `col` of `line` (a whole line of
// text): `{from, to, label, detail, info}` with `from`/`to` columns, or
// null. `side` is the hovered character's: -1 the one before `col`, 1 (or
// 0) the one at it; a pointer on no word character gets nothing. `json.encode` is looked up as a member of json, a hook after
// `function`, an option key on the `stream {` line or in
// `json.encode(v, {`, anything else among the globals. lua_editor.js
// shows it as a hover tooltip and skips strings and comments.
export function luaHover(line, col, side = 1, context = "step") {
  const docs = DOCS[context] || DOCS.step;
  if (!/\w/.test(line[side < 0 ? col - 1 : col] || "")) return null;
  let from = col;
  let to = col;
  while (from > 0 && /\w/.test(line[from - 1])) from--;
  while (to < line.length && /\w/.test(line[to])) to++;
  if (from === to) return null;

  const name = line.slice(from, to);
  const before = line.slice(0, from);
  const hit = (doc) => (doc ? { from, to, ...doc } : null);

  const member = before.match(/(?:^|[^\w.])([A-Za-z_]\w*)\.$/);
  if (member) return hit(docs.members[member[1]]?.get(name));
  if (/[.:]$/.test(before)) return null;

  if (/(?:^|[^\w.])function\s+$/.test(before)) return hit(HOOKS[name]);

  const table = /^\s*=(?!=)/.test(line.slice(to)) && optionTable(before);
  if (table) return hit((table.kind === "stream" ? STREAM_KEY_DOCS : OMIT_KEY_DOCS).get(name));

  // A mock's response table key: `status =`, `body =` and the like.
  if (context === "mock" && /^\s*=(?!=)/.test(line.slice(to)) && RESPONSE_KEY_DOCS.has(name)) {
    return hit(RESPONSE_KEY_DOCS.get(name));
  }

  return hit(docs.globals.get(name));
}
