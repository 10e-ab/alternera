// The JSON Schema editor's knowledge, without CodeMirror: the language
// `json_schema` of the code editor (lua_editor.js, json_schema.js), used
// by the Schemas tab's body field (PipelinesLive.SchemasTab).
//
//   tokenize(text)            JSON tokens with offsets; a string left open
//                             at the end is one token marked `open`.
//   parse(text)               the document as a tree that keeps offsets, or
//                             {error: {message, from, to}}.
//   cursorContext(text, pos)  where the cursor is: in a key or a value, of
//                             which container, at which path, and whether
//                             that container is a schema.
//   completions(text, pos, {names, tree})
//                             what to offer there: keywords where a schema's
//                             keys go; values after "type", "$ref",
//                             "$schema", "format"; a "required" list's
//                             property names from the sibling "properties".
//   hoverAt(text, pos)        a keyword's doc under the pointer.
//   lint(text, {names, self}) problems: syntax, unknown keywords (with the
//                             closest one), a type that is none, a stored
//                             schema that does not exist, a local reference
//                             that leads nowhere, a required property not
//                             declared, drafts 4 and 6.
//
// Run the tests with `node --test assets/js/lua_editor/json_schema_core.test.mjs`.

export const REGISTRY_PREFIX = "registry:";

export const SCHEMA_URLS = [
  { label: "https://json-schema.org/draft/2020-12/schema", detail: "2020-12, the default" },
  { label: "http://json-schema.org/draft-07/schema#", detail: "draft 7" },
];

const OLD_DIALECTS = ["draft-04/schema", "draft-06/schema"];

export const TYPES = ["object", "array", "string", "number", "integer", "boolean", "null"];

export const FORMATS = [
  "date-time",
  "date",
  "time",
  "duration",
  "email",
  "hostname",
  "ipv4",
  "ipv6",
  "uri",
  "uri-reference",
  "uuid",
  "regex",
  "json-pointer",
];

// keyword → [what its value is, the doc]. "schema": one schema; "map": an
// object of names to schemas; "list": an array of schemas; "items": a
// schema (or, in draft 7, an array of them); anything else is data.
export const KEYWORDS = {
  $schema: ["url", "The JSON Schema version: 2020-12 (the default) or draft 7. Drafts 4 and 6 cannot be stored."],
  $id: ["data", "A URI that identifies this schema."],
  $ref: [
    "ref",
    'Refers to another schema: "registry:<name>" for a stored one, "#/$defs/<name>" for one defined in this document.',
  ],
  $defs: ["map", "Schemas defined here to refer to with \"#/$defs/<name>\"."],
  definitions: ["map", "Draft 7's $defs: schemas to refer to with \"#/definitions/<name>\"."],
  $comment: ["data", "A note for whoever reads the schema; not checked."],
  $anchor: ["data", "A name to refer to this schema by, as \"#<name>\"."],
  $dynamicRef: ["data", "Refers to a schema by its $dynamicAnchor, chosen where the evaluation started."],
  $dynamicAnchor: ["data", "A name a $dynamicRef can refer to."],
  $recursiveRef: ["data", "2019-09's $dynamicRef: refers to the nearest $recursiveAnchor."],
  $recursiveAnchor: ["data", "2019-09's $dynamicAnchor: true marks where a $recursiveRef lands."],
  $vocabulary: ["data", "The vocabularies a meta-schema uses; for meta-schemas only."],
  title: ["data", "A short name for the value."],
  description: ["data", "What the value is."],
  default: ["data", "The value assumed when there is none; not checked."],
  examples: ["data", "Example values, as an array; not checked."],
  deprecated: ["data", "true when the value should no longer be sent."],
  readOnly: ["data", "true when the value is only ever sent back."],
  writeOnly: ["data", "true when the value is never sent back."],
  type: ["type", "The JSON type the value must have: one name, or an array of them."],
  enum: ["data", "The value must be one of these."],
  const: ["data", "The value must be exactly this."],
  properties: ["map", "An object's named properties, each with its own schema."],
  patternProperties: ["map", "Schemas for the properties whose names match a regular expression."],
  additionalProperties: ["schema", "The schema of the properties not named in properties: false allows none."],
  unevaluatedProperties: ["schema", "The schema of the properties no other keyword checked."],
  required: ["required", "The property names an object must have."],
  propertyNames: ["schema", "The schema every property name must match."],
  minProperties: ["data", "At least this many properties."],
  maxProperties: ["data", "At most this many properties."],
  dependentRequired: ["data", "When a property is there, the properties it needs too."],
  dependentSchemas: ["map", "When a property is there, the schema the object must also match."],
  dependencies: [
    "data",
    "Draft 7's dependentRequired and dependentSchemas in one: for each property name, the names or the schema its presence requires.",
  ],
  items: ["items", "The schema of an array's elements."],
  prefixItems: ["list", "The schemas of an array's first elements, in order."],
  additionalItems: ["schema", "Draft 7: the schema of the elements after a list of items."],
  unevaluatedItems: ["schema", "The schema of the elements no other keyword checked."],
  contains: ["schema", "At least one element must match this schema."],
  minContains: ["data", "At least this many elements match contains."],
  maxContains: ["data", "At most this many elements match contains."],
  minItems: ["data", "At least this many elements."],
  maxItems: ["data", "At most this many elements."],
  uniqueItems: ["data", "true when no two elements may be equal."],
  minLength: ["data", "A string's least length, in characters."],
  maxLength: ["data", "A string's greatest length, in characters."],
  pattern: ["data", "A regular expression a string must match."],
  format: ["format", "A string's format, such as date-time, email or uuid."],
  contentMediaType: ["data", "The media type of a string's content."],
  contentEncoding: ["data", "How a string's content is encoded, such as base64."],
  contentSchema: ["schema", "The schema a string's decoded content follows; an annotation, not checked."],
  minimum: ["data", "The least number allowed."],
  maximum: ["data", "The greatest number allowed."],
  exclusiveMinimum: ["data", "A number must be greater than this."],
  exclusiveMaximum: ["data", "A number must be less than this."],
  multipleOf: ["data", "A number must be a multiple of this."],
  allOf: ["list", "The value must match every one of these schemas."],
  anyOf: ["list", "The value must match at least one of these schemas."],
  oneOf: ["list", "The value must match exactly one of these schemas."],
  not: ["schema", "The value must not match this schema."],
  if: ["schema", "When the value matches this schema, then applies; else, else does."],
  then: ["schema", "Applies when the value matches if."],
  else: ["schema", "Applies when the value does not match if."],
};

// ---------------------------------------------------------------- tokens

const PUNCT = new Set(["{", "}", "[", "]", ":", ","]);

export function tokenize(text) {
  const tokens = [];
  let i = 0;
  while (i < text.length) {
    const c = text[i];
    if (/\s/.test(c)) {
      i += 1;
    } else if (PUNCT.has(c)) {
      tokens.push({ type: c, from: i, to: i + 1 });
      i += 1;
    } else if (c === '"') {
      let j = i + 1;
      let closed = false;
      while (j < text.length) {
        if (text[j] === "\\") j += 2;
        else if (text[j] === '"') {
          closed = true;
          j += 1;
          break;
        } else if (text[j] === "\n") break;
        else j += 1;
      }
      const end = Math.min(j, text.length);
      const raw = text.slice(i, end);
      tokens.push({ type: "string", from: i, to: end, open: !closed, value: unquote(raw, closed) });
      i = end;
    } else {
      const m = /^(-?\d+(\.\d+)?([eE][+-]?\d+)?|true|false|null)/.exec(text.slice(i));
      if (m) {
        tokens.push({ type: "scalar", from: i, to: i + m[0].length, value: m[0] });
        i += m[0].length;
      } else {
        const w = /^[^\s{}[\]:,"]+/.exec(text.slice(i));
        const len = w ? w[0].length : 1;
        tokens.push({ type: "bad", from: i, to: i + len, value: text.slice(i, i + len) });
        i += len;
      }
    }
  }
  return tokens;
}

function unquote(raw, closed) {
  const body = closed ? raw : raw + '"';
  try {
    return JSON.parse(body);
  } catch {
    return raw.slice(1, closed ? -1 : undefined);
  }
}

// ----------------------------------------------------------------- parse

// A node: {kind: "object", entries: [{key, keyFrom, keyTo, value}]},
// {kind: "array", items: [node]} or {kind: "string" | "number" | "boolean"
// | "null", value}, each with `from` and `to`.
export function parse(text) {
  const tokens = tokenize(text);
  let k = 0;

  const fail = (message, token) => {
    const at = token || { from: text.length, to: text.length };
    throw { message, from: at.from, to: Math.max(at.to, at.from + 1) };
  };

  const value = () => {
    const t = tokens[k];
    if (!t) fail("the JSON ends too soon");
    if (t.type === "{") return object();
    if (t.type === "[") return array();
    if (t.type === "string") {
      if (t.open) fail("a string is not closed", t);
      k += 1;
      return { kind: "string", value: t.value, from: t.from, to: t.to };
    }
    if (t.type === "scalar") {
      k += 1;
      const kind = t.value === "null" ? "null" : /^(true|false)$/.test(t.value) ? "boolean" : "number";
      return { kind, value: JSON.parse(t.value), from: t.from, to: t.to };
    }
    if (t.type === "bad") fail(`${t.value} is not JSON: text goes in quotes`, t);
    return fail(`a value is missing before ${t.type}`, t);
  };

  const object = () => {
    const open = tokens[k++];
    const node = { kind: "object", entries: [], from: open.from, to: open.to };
    if (tokens[k] && tokens[k].type === "}") {
      node.to = tokens[k++].to;
      return node;
    }
    for (;;) {
      const key = tokens[k];
      if (!key || key.type !== "string") fail("a key in quotes is expected here", key);
      if (key.open) fail("a key is not closed", key);
      k += 1;
      if (!tokens[k] || tokens[k].type !== ":") fail(`a colon is expected after "${key.value}"`, tokens[k] || key);
      k += 1;
      node.entries.push({ key: key.value, keyFrom: key.from, keyTo: key.to, value: value() });
      const next = tokens[k];
      if (next && next.type === ",") {
        k += 1;
        if (tokens[k] && tokens[k].type === "}") fail("a comma before } is not allowed in JSON", next);
      } else if (next && next.type === "}") {
        node.to = next.to;
        k += 1;
        return node;
      } else {
        fail("a comma or } is expected here", next);
      }
    }
  };

  const array = () => {
    const open = tokens[k++];
    const node = { kind: "array", items: [], from: open.from, to: open.to };
    if (tokens[k] && tokens[k].type === "]") {
      node.to = tokens[k++].to;
      return node;
    }
    for (;;) {
      node.items.push(value());
      const next = tokens[k];
      if (next && next.type === ",") {
        k += 1;
        if (tokens[k] && tokens[k].type === "]") fail("a comma before ] is not allowed in JSON", next);
      } else if (next && next.type === "]") {
        node.to = next.to;
        k += 1;
        return node;
      } else {
        fail("a comma or ] is expected here", next);
      }
    }
  };

  try {
    if (tokens.length === 0) fail("the schema is empty");
    const tree = value();
    if (k < tokens.length) fail("more follows the end of the JSON", tokens[k]);
    return { tree };
  } catch (error) {
    if (error && typeof error.message === "string" && "from" in error) return { error };
    throw error;
  }
}

// ---------------------------------------------------- where a path leads

// What the container at `path` (keys and indices from the root) is:
// "schema", "map" (names to schemas), "list" (schemas), "items" (a schema
// or a list of them) or "data".
export function roleAt(path) {
  let role = "schema";
  for (const seg of path) role = step(role, seg);
  return role;
}

function step(role, seg) {
  if (role === "items") return typeof seg === "number" ? "schema" : step("schema", seg);
  if (role === "map") return "schema";
  if (role === "list") return "schema";
  if (role !== "schema") return "data";
  const kind = KEYWORDS[seg] && KEYWORDS[seg][0];
  if (kind === "map" || kind === "list" || kind === "items" || kind === "schema") return kind;
  return "data";
}

// An object whose role is this takes keywords: "items" is a schema when
// it is an object.
const keyed = (role) => role === "schema" || role === "items";

// The object node at `path` in `tree`, or null.
export function nodeAt(tree, path) {
  let node = tree;
  for (const seg of path) {
    if (!node) return null;
    if (node.kind === "object" && typeof seg === "string") {
      const entry = node.entries.find((e) => e.key === seg);
      node = entry ? entry.value : null;
    } else if (node.kind === "array" && typeof seg === "number") {
      node = node.items[seg] || null;
    } else {
      return null;
    }
  }
  return node;
}

// --------------------------------------------------------- the cursor

// Where `pos` is: {at: "key" | "value" | null, path (the container's),
// container ("object" | "array"), key (the entry whose value it is),
// role (roleAt the container), from (where the word being typed starts),
// prefix (what of it is typed, quotes left out), quoted (inside quotes),
// keys (the container's keys typed before the cursor)}.
export function cursorContext(text, pos) {
  const tokens = tokenize(text.slice(0, pos));
  const stack = [];
  let last = null;

  const top = () => stack[stack.length - 1];
  const valueDone = () => {
    const t = top();
    if (!t) return;
    t.state = "comma";
  };

  for (const t of tokens) {
    last = t;
    const frame = top();
    if (t.type === "{" || t.type === "[") {
      const seg = frame ? (frame.kind === "object" ? frame.key : frame.index) : null;
      stack.push({
        kind: t.type === "{" ? "object" : "array",
        seg,
        state: t.type === "{" ? "key" : "value",
        key: null,
        index: 0,
        keys: [],
      });
    } else if (t.type === "}" || t.type === "]") {
      stack.pop();
      valueDone();
    } else if (t.type === ":") {
      if (frame && frame.kind === "object") frame.state = "value";
    } else if (t.type === ",") {
      if (frame && frame.kind === "object") {
        frame.state = "key";
        frame.key = null;
      } else if (frame) {
        frame.state = "value";
        frame.index += 1;
      }
    } else if (t.type === "string" && frame && frame.kind === "object" && frame.state === "key") {
      if (!t.open) {
        frame.key = t.value;
        frame.keys.push(t.value);
        frame.state = "colon";
      }
    } else if (!t.open) {
      valueDone();
    }
  }

  const frame = top();
  if (!frame) return { at: tokens.length === 0 ? "value" : null, path: [], role: "schema", root: true };

  const path = stack.slice(1).map((f) => f.seg);
  const inOpenString = last && last.type === "string" && last.open && last.to === pos;
  const typing = !inOpenString && last && (last.type === "scalar" || last.type === "bad") && last.to === pos;
  const base = {
    path,
    container: frame.kind,
    role: roleAt(path),
    keys: frame.keys,
    quoted: inOpenString,
    from: inOpenString ? last.from + 1 : typing ? last.from : pos,
    prefix: inOpenString ? last.value : typing ? last.value : "",
  };

  if (frame.kind === "object" && frame.state === "key") return { ...base, at: "key" };
  if (frame.kind === "object" && frame.state === "value") return { ...base, at: "value", key: frame.key };
  if (frame.kind === "array" && frame.state === "value") return { ...base, at: "value", key: null, index: frame.index };
  return { ...base, at: null };
}

// ----------------------------------------------------------- completion

// The completion at `pos`: {from, to, options: [{label, apply, detail,
// info, type}]} or null; `to` (past `pos`) takes the closing quote the
// editor typed for a key, so the colon and the value follow it. `names` are the stored schemas a $ref may name; `tree`
// is the document's last tree that parsed (for "required" and local refs).
export function completions(text, pos, { names = [], tree = null } = {}) {
  const ctx = cursorContext(text, pos);
  if (!ctx.at) return null;

  if (ctx.at === "key") {
    if (!keyed(ctx.role)) return null;
    const typed = new Set(ctx.keys);
    const options = Object.entries(KEYWORDS)
      .filter(([name]) => !typed.has(name))
      .map(([name, [kind, info]]) => ({
        label: name,
        apply: keyInsert(name, kind, ctx.quoted),
        detail: kindLabel(kind),
        info,
        type: "property",
      }));
    const to = ctx.quoted && text[pos] === '"' ? pos + 1 : pos;
    return { from: ctx.from, to, options, quoted: ctx.quoted };
  }

  // A value: the parent object's key decides, inside an array the key of
  // the array.
  if (ctx.container === "object" && keyed(ctx.role)) {
    return valueCompletions(ctx.key, ctx, { names, tree });
  }
  if (ctx.container === "array") {
    const arrayKey = ctx.path[ctx.path.length - 1];
    const parentPath = ctx.path.slice(0, -1);
    if (typeof arrayKey === "string" && keyed(roleAt(parentPath))) {
      if (arrayKey === "required") return requiredCompletions(ctx, parentPath, tree);
      if (arrayKey === "type") return stringOptions(ctx, TYPES.map((t) => ({ label: t, detail: "type" })));
    }
  }
  return null;
}

export function kindLabel(kind) {
  return (
    {
      map: "names → schemas",
      list: "[schemas]",
      items: "schema",
      schema: "schema",
      ref: "reference",
      type: "type",
      required: "[names]",
      format: "format",
      url: "version",
    }[kind] || "value"
  );
}

// A keyword with its colon and a starting value: the cursor ends where
// the value is to be typed.
function keyInsert(name, kind, quoted) {
  const head = quoted ? `${name}"` : `"${name}"`;
  const start = {
    map: ": {}",
    list: ": []",
    required: ": []",
    schema: ": {}",
    items: ": {}",
    type: ": ",
    ref: ": ",
    format: ": ",
    url: ": ",
  }[kind];
  return head + (start === undefined ? ": " : start);
}

function valueCompletions(key, ctx, { names, tree }) {
  switch (key) {
    case "type":
      return stringOptions(ctx, TYPES.map((t) => ({ label: t, detail: "type" })));
    case "format":
      return stringOptions(ctx, FORMATS.map((f) => ({ label: f, detail: "format" })));
    case "$schema":
      return stringOptions(ctx, SCHEMA_URLS);
    case "$ref":
      return stringOptions(ctx, [
        ...names.map((n) => ({ label: REGISTRY_PREFIX + n, detail: "stored schema" })),
        ...localRefs(tree).map((r) => ({ label: r, detail: "in this schema" })),
      ]);
    case "required":
      return null;
    default:
      return null;
  }
}

function requiredCompletions(ctx, parentPath, tree) {
  const parent = tree && nodeAt(tree, parentPath);
  const props = parent && parent.kind === "object" && parent.entries.find((e) => e.key === "properties");
  if (!props || props.value.kind !== "object") return null;
  const listed = new Set();
  const required = parent.entries.find((e) => e.key === "required");
  if (required && required.value.kind === "array") {
    for (const item of required.value.items) if (item.kind === "string") listed.add(item.value);
  }
  const options = props.value.entries
    .map((e) => e.key)
    .filter((name) => !listed.has(name) || name === ctx.prefix)
    .map((name) => ({ label: name, detail: "property" }));
  return stringOptions(ctx, options);
}

// String values: in quotes or not yet, the pick brings its own.
function stringOptions(ctx, options) {
  if (options.length === 0) return null;
  return {
    from: ctx.from,
    to: ctx.from + ctx.prefix.length,
    quoted: ctx.quoted,
    options: options.map((o) => ({
      label: o.label,
      apply: ctx.quoted ? o.label : JSON.stringify(o.label),
      detail: o.detail,
      info: o.info,
      type: "constant",
    })),
  };
}

function localRefs(tree) {
  if (!tree || tree.kind !== "object") return [];
  const refs = [];
  for (const section of ["$defs", "definitions"]) {
    const entry = tree.entries.find((e) => e.key === section);
    if (entry && entry.value.kind === "object") {
      for (const def of entry.value.entries) refs.push(`#/${section}/${def.key}`);
    }
  }
  return refs;
}

// ---------------------------------------------------------------- hover

// The doc of the keyword under `pos`: {from, to, label, detail, info} or
// null; only a key of a schema object.
export function hoverAt(text, pos) {
  const tokens = tokenize(text);
  const index = tokens.findIndex((t) => t.type === "string" && t.from <= pos && pos <= t.to);
  if (index < 0) return null;
  const token = tokens[index];
  if (!tokens[index + 1] || tokens[index + 1].type !== ":") return null;
  const ctx = cursorContext(text, token.from);
  if (ctx.at !== "key" || !keyed(ctx.role)) return null;
  const entry = KEYWORDS[token.value];
  if (!entry) return null;
  return { from: token.from, to: token.to, label: token.value, detail: kindLabel(entry[0]), info: entry[1] };
}

// ----------------------------------------------------------------- lint

// [{from, to, severity, message}] for `text`. `names` are the stored
// schemas; `self` the name this schema is saved under (a reference to it
// is allowed).
export function lint(text, { names = null, self = null } = {}) {
  if (text.trim() === "") return [{ from: 0, to: 0, severity: "error", message: "The schema is empty" }];
  const { tree, error } = parse(text);
  if (error) return [{ from: error.from, to: Math.min(error.to, text.length), severity: "error", message: error.message }];
  const out = [];
  if (tree.kind !== "object") {
    out.push({ from: tree.from, to: tree.to, severity: "error", message: "A stored schema is a JSON object" });
    return out;
  }
  const known = names ? new Set([...names, ...(self ? [self] : [])]) : null;
  walk(tree, "schema", { tree, known, out, root: true });
  return out.sort((a, b) => a.from - b.from);
}

function walk(node, role, env) {
  if (role === "data") return;
  if (role === "map") {
    if (node.kind !== "object") return problem(env, node, "error", "this is an object of names to schemas");
    for (const e of node.entries) walk(e.value, "schema", env);
    return;
  }
  if (role === "list") {
    if (node.kind !== "array") return problem(env, node, "error", "this is an array of schemas");
    for (const item of node.items) walk(item, "schema", env);
    return;
  }
  if (role === "items") {
    if (node.kind === "array") {
      for (const item of node.items) walk(item, "schema", env);
      return;
    }
    return walk(node, "schema", env);
  }
  // A schema: an object or a boolean.
  if (node.kind === "boolean") return;
  if (node.kind !== "object") return problem(env, node, "error", "a schema is an object, or true or false");
  const root = env.root;
  env.root = false;
  for (const entry of node.entries) checkEntry(entry, node, env, root);
}

function checkEntry(entry, parent, env, root) {
  const { key, value } = entry;
  const spec = KEYWORDS[key];
  const at = { from: entry.keyFrom, to: entry.keyTo };
  if (!spec) {
    const near = closest(key);
    problem(
      env,
      at,
      "warning",
      near
        ? `"${key}" is not a JSON Schema keyword; did you mean "${near}"? It is ignored as it is`
        : `"${key}" is not a JSON Schema keyword, so nothing checks it`,
    );
    return;
  }
  const [kind] = spec;
  switch (kind) {
    case "type":
      checkType(value, env);
      break;
    case "ref":
      checkRef(value, env);
      break;
    case "url":
      if (value.kind === "string" && OLD_DIALECTS.some((d) => value.value.includes(d))) {
        problem(env, value, "error", "a stored schema is in 2020-12 or draft 7; drafts 4 and 6 cannot be referred to");
      } else if (!root) {
        problem(env, at, "warning", "$schema counts only at the top");
      }
      break;
    case "required":
      checkRequired(value, parent, env);
      break;
    case "format":
      if (value.kind !== "string") problem(env, value, "error", "format is a name, such as date-time");
      break;
    default:
      walk(value, kind === "map" || kind === "list" || kind === "items" || kind === "schema" ? kind : "data", env);
  }
}

function checkType(value, env) {
  const names = value.kind === "array" ? value.items : [value];
  for (const n of names) {
    if (n.kind !== "string" || !TYPES.includes(n.value)) {
      const shown = n.kind === "string" ? `"${n.value}"` : "this";
      problem(env, n, "error", `${shown} is not a type: use ${TYPES.join(", ")}`);
    }
  }
}

function checkRef(value, env) {
  if (value.kind !== "string") return problem(env, value, "error", "$ref is a reference in quotes");
  const ref = value.value;
  if (ref.startsWith(REGISTRY_PREFIX)) {
    const name = ref.slice(REGISTRY_PREFIX.length);
    if (env.known && !env.known.has(name)) problem(env, value, "error", `no schema named ${name} in the registry`);
  } else if (ref.startsWith("#/")) {
    // A % that starts no escape is no URI: say so rather than throw out of
    // the linter, which would drop every other mark.
    let path;
    try {
      path = ref
        .slice(2)
        .split("/")
        .map((s) => decodeURIComponent(s.replace(/~1/g, "/").replace(/~0/g, "~")));
    } catch {
      return problem(env, value, "error", "the reference has a % that starts no escape: write %25 for a %");
    }
    if (!nodeAt(env.tree, path.map((s) => (/^\d+$/.test(s) ? Number(s) : s)))) {
      problem(env, value, "error", `nothing at ${ref} in this schema`);
    }
  }
}

// Keywords beside "required" through which a property may be declared
// other than in "properties": with any of them a name missing there is no
// sign of a typo.
const DECLARED_ELSEWHERE = ["patternProperties", "allOf", "anyOf", "oneOf", "if", "then", "else", "dependentSchemas", "dependencies", "$ref", "$dynamicRef"];

function checkRequired(value, parent, env) {
  if (value.kind !== "array") return problem(env, value, "error", "required is an array of property names");
  const props = parent.entries.find((e) => e.key === "properties");
  // additionalProperties written out and not false lets any name in.
  const additional = parent.entries.find((e) => e.key === "additionalProperties");
  const open =
    (additional && !(additional.value.kind === "boolean" && additional.value.value === false)) ||
    parent.entries.some((e) => DECLARED_ELSEWHERE.includes(e.key));
  const declared =
    !open && props && props.value.kind === "object" ? new Set(props.value.entries.map((e) => e.key)) : null;
  for (const item of value.items) {
    if (item.kind !== "string") problem(env, item, "error", "a property name is text in quotes");
    else if (declared && !declared.has(item.value)) {
      problem(env, item, "warning", `${item.value} is required but not among the properties`);
    }
  }
}

function problem(env, node, severity, message) {
  env.out.push({ from: node.from, to: node.to, severity, message });
}

// The keyword at most two edits from `word`, or null.
export function closest(word) {
  let best = null;
  let bestDistance = 3;
  for (const name of Object.keys(KEYWORDS)) {
    const d = distance(word.toLowerCase(), name.toLowerCase());
    if (d < bestDistance) {
      best = name;
      bestDistance = d;
    }
  }
  return best;
}

function distance(a, b) {
  if (Math.abs(a.length - b.length) > 2) return 3;
  const row = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i += 1) {
    let prev = row[0];
    row[0] = i;
    for (let j = 1; j <= b.length; j += 1) {
      const temp = row[j];
      row[j] = Math.min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1));
      prev = temp;
    }
  }
  return row[b.length];
}
