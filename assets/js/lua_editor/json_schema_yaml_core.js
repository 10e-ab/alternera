// The JSON Schema editor's knowledge for a schema written as YAML, without
// CodeMirror: the language `json_schema_yaml` of the code editor
// (lua_editor.js, json_schema_yaml.js), used by a stored schema's text
// (PipelinesLive.SchemaForm). What a keyword is, its doc and the values
// it takes are json_schema_core.js's; where the cursor is comes from the
// text's indentation alone (yaml_text.js's yamlPath), so a half-typed
// text that YAML cannot read still has a place. YAML that does not read
// is the server's to say (YamlText.read, pushed as diagnostics).
//
//   parseLine(text)            one line's shape: indentation, dash, key (a
//                              `$ref`, a quoted name), value, comment cut.
//   skippedLines(lines)        the lines that are not YAML's structure: a
//                              block scalar's text, a flow collection or a
//                              quoted text running over several lines.
//   completions(text, pos, {names})
//                              keywords where a schema's keys go; values
//                              after `type`, `format`, `$schema`, `$ref`;
//                              a `type` list's types and a `required`
//                              list's property names.
//   hoverAt(text, pos)         a keyword's doc under the pointer.
//   lint(text, {names})        unknown keywords (with the closest one), a
//                              type that is none, a stored schema or a
//                              local definition that does not exist, a
//                              `#` reference YAML reads as a comment.
//
// Offsets in and out are into the whole text. Run the tests with
// `node --test assets/js/lua_editor/json_schema_yaml_core.test.mjs`.

import { KEYWORDS, TYPES, FORMATS, SCHEMA_URLS, REGISTRY_PREFIX, roleAt, closest, kindLabel } from "./json_schema_core.js";
import { linePath, unquote } from "./yaml_text.js";

// A key: quoted, or plain (no `: ` inside, not starting with a YAML
// indicator), then its colon.
const KEY =
  /^("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|[^\s"'#[\]{},&*!|>%@`?-][^\s:#]*(?:[ \t]+[^\s:#]+)*)[ \t]*:(?:[ \t]+(.*)|$)/;

// A value or an item as written, its comment cut off: a quoted text up to
// its closing quote, else what comes before ` #`.
function cleanValue(raw) {
  const text = raw.trim();
  if (text === "" || text.startsWith("#")) return "";
  const quoted = /^("(?:[^"\\]|\\.)*"|'(?:[^']|'')*')/.exec(text);
  if (quoted) return quoted[1];
  const comment = text.search(/\s#/);
  return (comment >= 0 ? text.slice(0, comment) : text).trim();
}

// One line read for its shape, as yaml_text.js's parseLine (which its
// yamlPath takes), with the keys a schema has that it does not read: a
// `$`, a quoted property name. `keyEnd` is the column after the key as
// written; `rawValue` the text after the colon, comment and all.
export function parseLine(text) {
  const m = /^(\s*)(-\s+|-$)?(.*)$/.exec(text);
  const indent = m[1].length;
  const dash = m[2] !== undefined ? indent : null;
  const keyCol = indent + (m[2] ? m[2].length : 0);
  const rest = m[3];
  const trimmed = rest.trim();
  const km = KEY.exec(rest);
  const blank = (trimmed === "" && dash === null) || trimmed.startsWith("#");

  if (km && !blank) {
    const rawValue = km[2] || "";
    return {
      indent,
      dash,
      keyCol,
      key: unquote(km[1]),
      keyEnd: keyCol + km[1].length,
      value: cleanValue(rawValue),
      rawValue: rawValue.trim(),
      item: null,
      blank,
    };
  }

  return {
    indent,
    dash,
    keyCol,
    key: null,
    keyEnd: keyCol,
    value: null,
    rawValue: null,
    item: dash !== null ? cleanValue(rest) : null,
    blank,
  };
}

const BLOCK = /^[|>][-+0-9]*$/;

// How many brackets a text opens and does not close, quotes left out.
function depth(text) {
  let d = 0;
  let quote = null;
  for (let i = 0; i < text.length; i += 1) {
    const c = text[i];
    if (quote) {
      if (c === "\\" && quote === '"') i += 1;
      else if (c === quote) quote = null;
    } else if (c === '"' || c === "'") quote = c;
    else if (c === "#" && (i === 0 || /\s/.test(text[i - 1]))) break;
    else if (c === "[" || c === "{") d += 1;
    else if (c === "]" || c === "}") d -= 1;
  }
  return d;
}

// The indices of the lines that are not YAML's structure: a block
// scalar's lines (`description: |` and every line under it indented
// deeper than its key, blank ones included) and the lines a flow
// collection runs on to after its first.
export function skippedLines(lines) {
  const out = new Set();
  let blockCol = null;
  let open = 0;

  lines.forEach((text, index) => {
    if (open > 0) {
      out.add(index);
      open = Math.max(0, open + depth(text));
      return;
    }

    const indent = text.length - text.trimStart().length;
    if (blockCol !== null) {
      if (text.trim() === "" || indent > blockCol) {
        out.add(index);
        return;
      }
      blockCol = null;
    }

    const p = parseLine(text);
    if (p.blank) return;
    const value = p.key !== null ? p.value : p.item;
    if (!value) return;
    if (BLOCK.test(value)) blockCol = p.key !== null ? p.keyCol : p.dash;
    else if (value.startsWith("[") || value.startsWith("{")) open = Math.max(0, depth(value));
  });

  return out;
}

// ------------------------------------------------------------ the place

// The lines as their structure: skipped lines blanked.
export function shape(lines) {
  const skip = skippedLines(lines);
  return { skip, shaped: lines.map((text, i) => (skip.has(i) ? "" : text)) };
}

const pathOf = (shaped, index, indent, dash) => linePath(shaped, index, indent, dash, parseLine);

// The JSON path a YAML path stands for: a key's name, a list item's
// index (any number: roleAt asks only whether it is one).
const segments = (path) => path.map((s) => (s.item ? 0 : s.key));

// An object whose role is this takes keywords ("items" is a schema when
// it is a mapping).
const keyed = (role) => role === "schema" || role === "items";

const roleOf = (path) => roleAt(segments(path));

// The keys of the mapping a key at column `col` on line `index` is in,
// with their lines: its siblings above (to the item's dash when it is a
// list item's) and below.
export function mappingKeys(shaped, index, col, itemStart) {
  const keys = {};

  if (!itemStart) {
    for (let i = index - 1; i >= 0; i -= 1) {
      const p = parseLine(shaped[i]);
      if (p.blank) continue;
      if (p.keyCol === col && p.key !== null) {
        keys[p.key] = i;
        if (p.dash !== null) break;
      } else if (p.indent < col) break;
    }
  }

  for (let i = index + 1; i < shaped.length; i += 1) {
    const p = parseLine(shaped[i]);
    if (p.blank) continue;
    if (p.indent < col) break;
    if (p.dash === null && p.indent === col && p.key !== null) keys[p.key] = i;
  }

  return keys;
}

// The keys of the mapping under the key on `line`, with their lines.
export function childKeys(shaped, line) {
  const parent = parseLine(shaped[line]);
  const keys = {};
  let col = null;

  for (let i = line + 1; i < shaped.length; i += 1) {
    const p = parseLine(shaped[i]);
    if (p.blank) continue;
    if (p.indent <= parent.keyCol) break;
    if (col === null) col = p.keyCol;
    if (p.keyCol < col) break;
    if (p.keyCol === col && p.key !== null) keys[p.key] = i;
  }

  return keys;
}

// The plain items of the list under the key on `line`.
function listItems(shaped, line) {
  const parent = parseLine(shaped[line]);
  const items = [];

  for (let i = line + 1; i < shaped.length; i += 1) {
    const p = parseLine(shaped[i]);
    if (p.blank) continue;
    if (p.indent < parent.keyCol || (p.indent === parent.keyCol && p.dash === null)) break;
    if (p.dash !== null && p.item !== null && p.indent <= parent.keyCol + 2) items.push(unquote(p.item));
  }

  return items;
}

// The top-level definitions a local `$ref` may name.
export function localRefs(shaped) {
  const refs = [];
  shaped.forEach((text, line) => {
    const p = parseLine(text);
    if (p.blank || p.indent !== 0 || p.dash !== null) return;
    if (p.key !== "$defs" && p.key !== "definitions") return;
    for (const name of Object.keys(childKeys(shaped, line))) refs.push(`#/${p.key}/${name}`);
  });
  return refs;
}

// A text as a YAML scalar: quoted when plain it would read as something
// else (a number, a boolean, null) or not read at all.
export function yamlScalar(text) {
  if (/^(?:true|false|null|~|yes|no|on|off|y|n)$/i.test(text)) return JSON.stringify(text);
  if (/^[-+.]?\d/.test(text) || /^[\s#&*!|>'"%@`[\]{},?:-]/.test(text) || /:\s|\s#|\s$/.test(text)) {
    return JSON.stringify(text);
  }
  return text;
}

// --------------------------------------------------------- completion

// A keyword with its colon: a schema's or a map's value goes on the next
// line, indented under it; a list's starts its first item.
function keyApply(name, kind, col) {
  const under = " ".repeat(col + 2);
  if (kind === "map" || kind === "schema" || kind === "items") return `${name}:\n${under}`;
  if (kind === "list" || kind === "required") return `${name}:\n${under}- `;
  return `${name}: `;
}

const constant = (label, apply, detail, info) => ({ label, apply, detail, info, type: "constant" });

// The completion at `pos`: {from, to, options: [{label, apply, detail,
// info, type}]} or null. `names` are the stored schemas a `$ref` may
// name.
export function completions(text, pos, { names = [] } = {}) {
  const lines = text.split("\n");
  const before = text.slice(0, pos);
  const index = before.split("\n").length - 1;
  const lineStart = before.lastIndexOf("\n") + 1;
  const textBefore = before.slice(lineStart);
  const { skip, shaped } = shape(lines);
  if (skip.has(index)) return null;

  // A key being typed, or a list item.
  const keyMatch = /^(\s*)(-\s+)?([$\w-]*)$/.exec(textBefore);
  if (keyMatch) {
    const indent = keyMatch[1].length;
    const col = indent + (keyMatch[2] ? keyMatch[2].length : 0);
    const typed = keyMatch[3];
    const path = pathOf(shaped, index, indent, !!keyMatch[2]);

    if (keyMatch[2] && path.length >= 2) {
      const list = path[path.length - 2];
      const owner = path.slice(0, -2);
      if (list.key && keyed(roleOf(owner))) {
        const options = listValues(list, shaped, typed);
        if (options) return options.length ? { from: lineStart + col, to: pos, options } : null;
      }
    }

    if (!keyed(roleOf(path))) return null;
    const present = mappingKeys(shaped, index, col, !!keyMatch[2]);
    const options = Object.entries(KEYWORDS)
      .filter(([name]) => !(name in present) || name === typed)
      .map(([name, [kind, info]]) => ({
        label: name,
        apply: keyApply(name, kind, col),
        detail: kindLabel(kind),
        info,
        type: "property",
      }));
    return { from: lineStart + col, to: pos, options };
  }

  // A value after `key: `.
  const valueMatch = /^(\s*)(-\s+)?([$\w-]+)\s*:\s+(["']?)([^\s"']*)$/.exec(textBefore);
  if (valueMatch) {
    const path = pathOf(shaped, index, valueMatch[1].length, !!valueMatch[2]);
    if (!keyed(roleOf(path))) return null;
    const quoted = valueMatch[4] !== "";
    const prefix = valueMatch[5];
    const options = keyValues(valueMatch[3], shaped, names, quoted);
    if (!options || options.length === 0) return null;
    return { from: lineStart + textBefore.length - prefix.length, to: pos, options, quoted };
  }

  return null;
}

// The values of a keyword written after its colon.
function keyValues(key, shaped, names, quoted) {
  const apply = (label) => (quoted ? label : yamlScalar(label));
  switch (key) {
    case "type":
      return TYPES.map((t) => constant(t, apply(t), "type"));
    case "format":
      return FORMATS.map((f) => constant(f, apply(f), "format"));
    case "$schema":
      return SCHEMA_URLS.map((u) => constant(u.label, u.label, u.detail));
    case "$ref":
      return [
        ...names.map((n) => constant(REGISTRY_PREFIX + n, apply(REGISTRY_PREFIX + n), "stored schema")),
        ...localRefs(shaped).map((r) => constant(r, apply(r), "in this schema")),
      ];
    default:
      return null;
  }
}

// The items of a keyword's list: a `type` list's types, a `required`
// list's property names (the sibling `properties`' keys not listed yet);
// null for any other list.
function listValues(list, shaped, typed) {
  if (list.key === "type") return TYPES.map((t) => constant(t, yamlScalar(t), "type"));
  if (list.key !== "required") return null;

  const col = parseLine(shaped[list.line]).keyCol;
  const siblings = mappingKeys(shaped, list.line, col, parseLine(shaped[list.line]).dash !== null);
  if (!("properties" in siblings)) return [];
  const listed = new Set(listItems(shaped, list.line));
  return Object.keys(childKeys(shaped, siblings.properties))
    .filter((name) => !listed.has(name) || name === typed)
    .map((name) => constant(name, yamlScalar(name), "property"));
}

// ---------------------------------------------------------------- hover

// The doc of the keyword under `pos`: {from, to, label, detail, info} or
// null; only a key of a schema mapping.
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
  const entry = KEYWORDS[p.key];
  if (!entry || !keyed(roleOf(pathOf(shaped, index, p.indent, p.dash !== null)))) return null;
  return {
    from: lineStart + p.keyCol,
    to: lineStart + p.keyEnd,
    label: p.key,
    detail: kindLabel(entry[0]),
    info: entry[1],
  };
}

// ----------------------------------------------------------------- lint

// [{from, to, severity, message}] for `text`, sorted. `names` are the
// stored schemas (with the one being written): a `registry:` reference
// is checked only when they are given.
export function lint(text, { names = null } = {}) {
  const lines = text.split("\n");
  const { shaped } = shape(lines);
  const known = names ? new Set(names) : null;
  const locals = new Set(localRefs(shaped));
  const out = [];
  let lineStart = 0;

  shaped.forEach((line, index) => {
    const start = lineStart;
    lineStart += lines[index].length + 1;
    const p = parseLine(line);
    if (p.blank) return;
    const mark = (from, to, severity, message) =>
      out.push({ from: start + from, to: start + to, severity, message });

    if (p.key !== null) {
      const path = pathOf(shaped, index, p.indent, p.dash !== null);
      if (!keyed(roleOf(path))) return;
      lintKey(p, line, mark, { known, locals });
    } else if (p.item !== null && p.item !== "") {
      // An item of a `type` list.
      const path = pathOf(shaped, index, p.indent, true);
      const list = path[path.length - 2];
      if (list && list.key === "type" && keyed(roleOf(path.slice(0, -2)))) {
        const from = p.keyCol;
        checkType(p.item, from, from + p.item.length, mark);
      }
    }
  });

  return out.sort((a, b) => a.from - b.from);
}

function lintKey(p, line, mark, { known, locals }) {
  const spec = KEYWORDS[p.key];
  if (!spec) {
    if (p.key === "<<") return;
    const near = closest(p.key);
    mark(
      p.keyCol,
      p.keyEnd,
      "warning",
      near
        ? `"${p.key}" is not a JSON Schema keyword; did you mean "${near}"? It is ignored as it is`
        : `"${p.key}" is not a JSON Schema keyword, so nothing checks it`,
    );
    return;
  }

  const valueFrom = p.value ? line.indexOf(p.value, p.keyEnd) : -1;

  if (p.key === "type" && p.value) {
    if (/^[&*!]/.test(p.value)) return;
    if (p.value.startsWith("[")) {
      // A flow list on its line: each item where it is.
      const inner = p.value.replace(/^\[|\]$/g, "");
      let offset = valueFrom + 1;
      for (const part of inner.split(",")) {
        const item = part.trim();
        const at = offset + part.indexOf(item);
        if (item) checkType(item, at, at + item.length, mark);
        offset += part.length + 1;
      }
    } else {
      checkType(p.value, valueFrom, valueFrom + p.value.length, mark);
    }
  }

  if (p.key === "$ref") {
    if (!p.value && p.rawValue && p.rawValue.startsWith("#")) {
      mark(p.keyCol, p.keyEnd, "error", 'a reference that starts with # is a comment to YAML: put it in quotes ("#/$defs/…")');
      return;
    }
    const ref = unquote(p.value || "");
    if (ref.startsWith(REGISTRY_PREFIX)) {
      const name = ref.slice(REGISTRY_PREFIX.length);
      if (known && !known.has(name)) {
        mark(valueFrom, valueFrom + p.value.length, "error", `no schema named ${name} in the registry`);
      }
    } else if (/^#\/(\$defs|definitions)\/[^/]+$/.test(ref) && !locals.has(ref)) {
      mark(valueFrom, valueFrom + p.value.length, "error", `nothing at ${ref} in this schema`);
    }
  }
}

// One type as written: a name of TYPES, `"null"` in quotes.
function checkType(written, from, to, mark) {
  if (/^[&*!]/.test(written)) return;
  const name = unquote(written);
  const quoted = name !== written;
  if (!quoted && (name === "null" || name === "~")) {
    mark(from, to, "error", 'null without quotes is YAML\'s null, not the type: write "null"');
  } else if (!TYPES.includes(name)) {
    mark(from, to, "error", `"${name}" is not a type: use ${TYPES.join(", ")}`);
  }
}
