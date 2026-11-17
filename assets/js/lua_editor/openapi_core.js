// The OpenAPI 3.1 document's completion and hover, without CodeMirror (an
// API definition's Document editor, `language: "yaml"`; openapi_spec.js
// says what each object holds). Where the cursor is comes from the text's
// indentation (yaml_text.js's yamlPath, with json_schema_yaml_core.js's
// line reading: a `$ref`, a quoted key), walked through the objects from
// the document's root; a half-typed text still has a place.
//
//   completions(text, pos, {names, explicit})
//       keys: an object's fields not written yet, or a map's usual names
//       (statuses, media types, headers, the security schemes); values: a
//       field's few values, true/false, a `$ref`'s targets (the document's
//       components of that kind; for a schema also the tenant's stored
//       schemas, `names`, as registry:<name>). Inside a schema, the JSON
//       Schema editor's own (json_schema_yaml_core.js), over the schema's
//       lines moved to the left edge and back.
//   hoverAt(text, pos)
//       the doc of the field under the pointer, or the JSON Schema
//       keyword's inside a schema.
//
// Offsets in and out are into the whole text. Run the tests with
// `node --test assets/js/lua_editor/openapi_core.test.mjs`.

import { OBJECTS, MEDIA_TYPE_KEYS } from "./openapi_spec.js";
import { yamlPath } from "./yaml_text.js";
import {
  parseLine,
  shape,
  mappingKeys,
  childKeys,
  yamlScalar,
  completions as schemaCompletions,
  hoverAt as schemaHoverAt,
} from "./json_schema_yaml_core.js";
import { REGISTRY_PREFIX } from "./json_schema_core.js";

const DEPENDENCIES_KEY = "x-alternera-dependencies";

// What a type names: {object}, {map, of, keys}, {list, of}, {schema},
// {scalar} (a string, a number, a boolean, anything).
function node(type, keys) {
  if (!type) return null;
  if (type === "schema") return { schema: true };
  if (type.startsWith("map:")) return { map: true, of: type.slice(4), keys: keys || defaultKeys(type.slice(4)) };
  if (type.startsWith("list:")) return { list: true, of: type.slice(5) };
  if (type.startsWith("ref:")) return { scalar: true };
  if (OBJECTS[type]) {
    const map = OBJECTS[type].$map;
    return map ? { map: true, of: map.type, keys: map.keys, securitySchemes: map.securitySchemes } : { object: type };
  }
  return { scalar: true };
}

// The names worth offering in a map of `of`: media types for content.
function defaultKeys(of) {
  return of === "MediaType" ? MEDIA_TYPE_KEYS : [];
}

// One step down from `at` by `step` ("[]" for a list item, else a key):
// the node there, with `field` (its spec entry) for an object's field;
// null where the document leaves the spec (an extension, an unknown key).
function down(at, step) {
  if (!at) return null;
  if (at.list) return step === "[]" ? node(at.of) : null;
  if (step === "[]") return null;
  if (at.map) return node(at.of);
  if (at.object) {
    if (step.startsWith("x-")) return null;
    const field = OBJECTS[at.object][step];
    return field ? { ...node(field.type, field.keys), field } : null;
  }
  return null;
}

// The node a path leads to: {at, schemaStep} where `schemaStep` is the
// index of the path's step whose value is a schema the rest is in (the
// JSON Schema editor's part), else null.
function walk(path) {
  let at = { object: "OpenAPI" };
  for (let i = 0; i < path.length; i += 1) {
    const step = path[i].item ? "[]" : path[i].key;
    at = down(at, step);
    if (!at) return { at: null, schemaStep: null };
    if (at.schema) return { at, schemaStep: i };
  }
  return { at, schemaStep: null };
}

// A key with its colon, and where its value goes: an object's or a map's
// on the next line, indented under it; a list's as its first item.
function keyApply(name, type, col) {
  const under = " ".repeat(col + 2);
  const n = node(type);
  const key = /^[\w$.\/-]+$/.test(name) && !/^\d/.test(name) ? name : JSON.stringify(name);
  if (n && (n.object || n.map || n.schema)) return `${key}:\n${under}`;
  if (n && n.list) return `${key}:\n${under}- `;
  return `${key}: `;
}

const option = (label, apply, detail, info, type = "property", boost) => ({ label, apply, detail, info, type, boost });

// A field's kind, as a completion's detail.
function kindOf(type) {
  if (type === "schema") return "schema";
  if (type.startsWith("map:")) return "map";
  if (type.startsWith("list:")) return "list";
  if (type.startsWith("ref:")) return "reference";
  return OBJECTS[type] ? "object" : type;
}

// The document's components of `kind` (`schemas`, `responses`), as
// `#/components/<kind>/<name>` references.
function componentRefs(shaped, kind) {
  const components = shaped.findIndex((text) => {
    const p = parseLine(text);
    return !p.blank && p.indent === 0 && p.dash === null && p.key === "components";
  });
  if (components < 0) return [];
  const sections = childKeys(shaped, components);
  if (!(kind in sections)) return [];
  return Object.keys(childKeys(shaped, sections[kind])).map((name) => `#/components/${kind}/${name}`);
}

// A `$ref`'s targets of `kind`, as values.
function refOptions(shaped, kind, names, quoted) {
  const apply = (label) => (quoted ? label : yamlScalar(label));
  const local = componentRefs(shaped, kind).map((r) => option(r, apply(r), "in this document", null, "constant"));
  if (kind !== "schemas") return local;
  const stored = names.map((n) => option(REGISTRY_PREFIX + n, apply(REGISTRY_PREFIX + n), "stored schema", null, "constant"));
  return [...stored, ...local];
}

// The completion at `pos`: {from, to, options} or null. `explicit` for
// Ctrl+Space, where an empty key position offers its keys too.
export function completions(text, pos, { names = [] } = {}) {
  const lines = text.split("\n");
  const before = text.slice(0, pos);
  const index = before.split("\n").length - 1;
  const lineStart = before.lastIndexOf("\n") + 1;
  const textBefore = before.slice(lineStart);
  const { skip, shaped } = shape(lines);
  if (skip.has(index)) return null;

  const keyMatch = /^(\s*)(-\s+)?([$\w./{}-]*)$/.exec(textBefore);
  const valueMatch = keyMatch ? null : /^(\s*)(-\s+)?(\S+?)\s*:\s+(["']?)([^\s"']*)$/.exec(textBefore);
  const match = keyMatch || valueMatch;
  if (!match) return null;

  const indent = match[1].length;
  const dash = !!match[2];
  const col = indent + (match[2] ? match[2].length : 0);
  const path = [...yamlPath(shaped, index, indent, parseLine), ...(dash ? [{ item: true, line: index }] : [])];
  const { at, schemaStep } = walk(path);

  if (schemaStep !== null) {
    // A `$ref` in a schema may also name the document's own schemas.
    if (valueMatch && unquoteKey(valueMatch[3]) === "$ref") {
      const quoted = valueMatch[4] !== "";
      const options = refOptions(shaped, "schemas", names, quoted);
      return options.length ? { from: pos - valueMatch[5].length, to: pos, options } : null;
    }
    return inSchema(lines, path[schemaStep], index, pos, lineStart, names);
  }
  if (!at) return null;

  if (keyMatch) return keyCompletions(shaped, at, index, col, dash, lineStart, pos, keyMatch[3], path);
  return valueCompletions(shaped, at, unquoteKey(valueMatch[3]), valueMatch[4] !== "", valueMatch[5], names, pos);
}

const unquoteKey = (key) => key.replace(/^(["'])(.*)\1$/, "$2");

// An object's fields not written yet, or a map's usual names.
function keyCompletions(shaped, at, index, col, dash, lineStart, pos, typed, path) {
  const present = mappingKeys(shaped, index, col, dash);
  const free = (name) => !(name in present) || name === typed;

  let options = [];
  if (at.object) {
    options = Object.entries(OBJECTS[at.object])
      .filter(([name]) => free(name))
      .map(([name, field]) => option(name, keyApply(name, field.type, col), kindOf(field.type), field.doc));
  } else if (at.map) {
    const keys = at.securitySchemes ? securitySchemeKeys(shaped) : at.keys || [];
    options = keys
      .filter(([name]) => free(name))
      .map(([name, detail]) => option(name, keyApply(name, at.of, col), detail, null, "property"));
  }
  // At the root, the dependencies key is openapi_completions.js's.
  if (path.length === 0) options = options.filter((o) => o.label !== DEPENDENCIES_KEY);
  return options.length ? { from: lineStart + col, to: pos, options } : null;
}

// The document's security schemes, for a security requirement's keys.
function securitySchemeKeys(shaped) {
  return componentRefs(shaped, "securitySchemes").map((ref) => [ref.split("/").pop(), "security scheme"]);
}

// A field's values after its colon.
function valueCompletions(shaped, at, key, quoted, prefix, names, pos) {
  if (!at.object) return null;
  const field = OBJECTS[at.object][key];
  if (!field) return null;
  const apply = (label) => (quoted ? label : yamlScalar(label));

  let options = null;
  if (field.type.startsWith("ref:")) options = refOptions(shaped, field.type.slice(4), names, quoted);
  else if (field.values) options = field.values.map((v) => option(v, apply(v), key, null, "constant"));
  else if (field.type === "boolean") options = ["true", "false"].map((v) => option(v, v, "boolean", null, "constant"));
  if (!options || options.length === 0) return null;
  return { from: pos - prefix.length, to: pos, options };
}

// The schema whose key is `step` (its line), read as a text of its own:
// its lines, moved left by the column its keys start at, go to the JSON
// Schema editor's completion, and its answer comes back moved right.
function schemaBlock(lines, step, index) {
  const owner = parseLine(lines[step.line]);
  let shift = null;
  let end = step.line + 1;
  for (; end < lines.length; end += 1) {
    const text = lines[end];
    const blank = text.trim() === "";
    const indent = text.length - text.trimStart().length;
    if (!blank && indent <= owner.keyCol && end !== index) break;
    if (!blank && (shift === null || indent < shift)) shift = indent;
  }
  if (shift === null) shift = owner.keyCol + 2;
  return { from: step.line + 1, to: end, shift };
}

function inSchema(lines, step, index, pos, lineStart, names) {
  const { from, to, shift } = schemaBlock(lines, step, index);
  const col = pos - lineStart;
  if (index < from || index >= to || col < shift) return null;

  const sub = lines.slice(from, to).map((text) => text.slice(Math.min(shift, text.length - text.trimStart().length)));
  let subPos = 0;
  for (let i = from; i < index; i += 1) subPos += sub[i - from].length + 1;
  const subLineStart = subPos;
  subPos += col - shift;

  const result = schemaCompletions(sub.join("\n"), subPos, { names });
  if (!result) return null;

  const pad = " ".repeat(shift);
  const back = (offset) => lineStart + shift + (offset - subLineStart);
  return {
    from: back(result.from),
    to: back(result.to),
    options: result.options.map((o) => ({
      ...o,
      apply: typeof o.apply === "string" ? o.apply.replace(/\n/g, `\n${pad}`) : o.apply,
    })),
  };
}

// The doc of the key under `pos`: {from, to, label, detail, info} or null.
export function hoverAt(text, pos) {
  const lines = text.split("\n");
  const before = text.slice(0, pos);
  const index = before.split("\n").length - 1;
  const lineStart = before.lastIndexOf("\n") + 1;
  const col = pos - lineStart;
  const { skip, shaped } = shape(lines);
  if (skip.has(index)) return null;

  const p = parseLine(shaped[index]);
  if (p.key === null || col < p.keyCol || col > p.keyEnd) return null;
  const path = [...yamlPath(shaped, index, p.indent, parseLine), ...(p.dash !== null ? [{ item: true, line: index }] : [])];
  const { at, schemaStep } = walk(path);

  if (schemaStep !== null) {
    const { from, to, shift } = schemaBlock(lines, path[schemaStep], index);
    if (index < from || index >= to) return null;
    const sub = lines.slice(from, to).map((t) => t.slice(Math.min(shift, t.length - t.trimStart().length)));
    let subLineStart = 0;
    for (let i = from; i < index; i += 1) subLineStart += sub[i - from].length + 1;
    const doc = schemaHoverAt(sub.join("\n"), subLineStart + col - shift);
    if (!doc) return null;
    return { ...doc, from: lineStart + shift + (doc.from - subLineStart), to: lineStart + shift + (doc.to - subLineStart) };
  }

  if (!at || !at.object) return null;
  const field = OBJECTS[at.object][p.key];
  if (!field) return null;
  return {
    from: lineStart + p.keyCol,
    to: lineStart + p.keyEnd,
    label: p.key,
    detail: `${at.object} · ${kindOf(field.type)}`,
    info: field.doc,
  };
}
