// What the Text layouts share (a pipeline's, pipeline_completions.js, and
// a test's, test_completions.js): reading where the cursor is in a YAML
// text from its indentation alone, so a half-typed text that YAML cannot
// read still has a place, and turning a dialect's knowledge of the
// document into completions and hover docs. Plain data, no CodeMirror
// imports: lua_editor.js turns the results into CodeMirror's.
//
// A dialect says what the document holds:
//   luaKey             the key whose block scalar is Lua (a Script step's
//                      `source: |`, a mock's `response_script: |`);
//   mappingAt(lines, path, schema)
//                      what holds a key at `path`: `{kind, keys, ...}`,
//                      kind "top" for the document itself, null for
//                      nothing it knows;
//   fieldsOf(mapping, schema)
//                      the keys that mapping takes: `{key, description,
//                      type, values, docs}`;
//   values(field, mapping, schema)
//                      (optional) the values of a field the dialect knows
//                      better than its `values` (a plugin, a pipeline);
//                      null for the field's own;
//   entryTemplates(mapping, schema)
//                      whole entries for a new list item, as snippets;
//   scalarList(names, schema)
//                      (optional) the items of a list of plain values at
//                      `names` (a catch's error types): `{label, info}`;
//   valueDoc(key, value, mapping, schema)
//                      (optional) the doc of a value after a key (a
//                      plugin's id): `{label, detail, info}`.

// One line read for its shape: its indentation, a list item's dash, the
// column its key starts at, the key and the text after the colon.
export function parseLine(text) {
  const m = /^(\s*)(-\s+|-$)?(.*)$/.exec(text);
  const indent = m[1].length;
  const dash = m[2] !== undefined ? indent : null;
  const keyCol = indent + (m[2] ? m[2].length : 0);
  const rest = m[3];
  const trimmed = rest.trim();
  const km = /^([A-Za-z_][\w-]*)\s*:(?:\s+(.*)|$)/.exec(rest);

  return {
    indent,
    dash,
    keyCol,
    key: km ? km[1] : null,
    value: km ? (km[2] || "").trim() : null,
    item: dash !== null && !km ? trimmed : null,
    blank: (trimmed === "" && dash === null) || trimmed.startsWith("#"),
  };
}

// A key opening a block scalar (`|`, `|-`, `>`, with an optional
// indentation indicator), alone or as a list item's first key.
export function blockKey(name) {
  return new RegExp(`^\\s*(?:-\\s+)?${name}\\s*:\\s*[|>][-+0-9]*\\s*(?:#.*)?$`);
}

// The indices of the lines that hold Lua: each one under a `luaKey`
// key indented deeper than it, blank lines included, as the colouring
// (pipeline_yaml.js) reads them.
export function luaLinesFor(lines, luaKey) {
  const out = new Set();
  let luaCol = null;
  let pendingCol = null;

  lines.forEach((text, index) => {
    const blank = text.trim() === "";
    const indent = text.length - text.trimStart().length;

    if (luaCol !== null && !blank && indent <= luaCol) luaCol = null;
    if (luaCol === null && pendingCol !== null && !blank) {
      if (indent > pendingCol) luaCol = pendingCol;
      pendingCol = null;
    }

    if (luaCol !== null) {
      out.add(index);
    } else if (luaKey.test(text)) {
      pendingCol = indent;
    }
  });

  return out;
}

// The keys and list items that hold a key at column `col` on line
// `index`, outermost first: `{key, line}` for a key, `{item: true, line}`
// for a list item (its dash's line). `parse` reads a line (`parseLine`
// unless a dialect's keys need more: a JSON Schema's `$ref`, a quoted
// property name).
export function yamlPath(lines, index, col, parse = parseLine) {
  const path = [];
  let at = col;

  for (let i = index - 1; i >= 0 && at > 0; i -= 1) {
    const p = parse(lines[i]);
    if (p.blank) continue;

    if (p.dash !== null && p.dash < at && p.keyCol >= at) {
      path.unshift({ item: true, line: i });
      at = p.dash;
    } else if (p.key && p.keyCol < at) {
      path.unshift({ key: p.key, line: i });
      at = p.keyCol;
      if (p.dash !== null) {
        path.unshift({ item: true, line: i });
        at = p.dash;
      }
    }
  }

  return path;
}

// The path to a key on line `index`, which starts at column `indent`: a
// list item's dash there is an item of its own, so the path is found from
// the dash's column (from the key's, a sibling item above would be taken
// for it) and the line's item added.
export function linePath(lines, index, indent, dash, parse = parseLine) {
  if (!dash) return yamlPath(lines, index, indent, parse);
  return [...yamlPath(lines, index, indent, parse), { item: true, line: index }];
}

// The path's steps as names: a key's name, "[]" for a list item.
export const pathNames = (path) => path.map((s) => (s.item ? "[]" : s.key));

// The keys of the list item that starts at `line` (its dash) and their
// values: the dash's own key and every key at its column below it.
export function itemKeys(lines, line) {
  const first = parseLine(lines[line]);
  const keys = {};
  if (first.key) keys[first.key] = first.value;

  for (let i = line + 1; i < lines.length; i += 1) {
    const p = parseLine(lines[i]);
    if (p.blank) continue;
    if (p.indent < first.keyCol) break;
    if (p.indent === first.keyCol && p.dash === null && p.key) keys[p.key] = p.value;
  }

  return keys;
}

// The keys of the mapping under the key on `line`, and their values: the
// keys at the first child's column, until a line indented less.
export function childKeys(lines, line) {
  const parent = parseLine(lines[line]);
  const keys = {};
  let col = null;

  for (let i = line + 1; i < lines.length; i += 1) {
    const p = parseLine(lines[i]);
    if (p.blank) continue;
    if (p.indent <= parent.keyCol) break;
    if (col === null) col = p.indent;
    if (p.indent < col) break;
    if (p.indent === col && p.dash === null && p.key) keys[p.key] = p.value;
  }

  return keys;
}

// The keys of the top-level mapping and their values.
export function topKeys(lines) {
  const keys = {};
  for (const text of lines) {
    const p = parseLine(text);
    if (!p.blank && p.indent === 0 && p.dash === null && p.key) keys[p.key] = p.value;
  }
  return keys;
}

// A value as typed: quotes taken off.
export function unquote(value) {
  if (!value) return value;
  const m = /^(["'])(.*)\1$/.exec(value);
  return m ? m[2] : value;
}

// A condition's fields: its type, negate, and its type's operator and
// keys (the server's `conditions`, `Pipelines.Catalogue`'s vocabulary).
export function conditionFields(type, schema) {
  const types = schema.conditions || [];
  const fields = [
    { key: "type", type: "enum", values: types.map((c) => c.type), description: "The condition's type." },
    { key: "negate", type: "boolean", description: "Inverts the condition." },
  ];
  const condition = types.find((c) => c.type === type);
  if (!condition) return fields;
  if (condition.operators && condition.operators.length) {
    fields.push({ key: "operator", type: "enum", values: condition.operators, description: "How the value is compared." });
  }
  for (const [key, description] of Object.entries(condition.keys || {})) {
    fields.push({ key, type: "string", description });
  }
  return fields;
}

// A whole entry for a new list item: CodeMirror's snippet (`${…}` a field
// Tab moves through; its lines after the first are indented by the item's
// line, so they carry the dash's two columns).
export const entry = (label, detail, snippet, info) => ({ label, detail, snippet, info, type: "text", boost: 1 });

// One entry per condition type.
export function conditionTemplates(schema) {
  return (schema.conditions || []).map((c) => {
    const keys = Object.keys(c.keys || {});
    const operator = c.operators && c.operators.length ? `\n  operator: \${${c.operators[0]}}` : "";
    const rest = keys.map((k) => `\n  ${k}: \${}`).join("");
    return entry(`${c.type} condition`, keys.join(", "), `type: ${c.type}${operator}${rest}`, Object.values(c.keys || {})[0]);
  });
}

// The values a field takes, for completion: `{label, info}`.
function valuesOf(field, mapping, schema, dialect) {
  if (!field) return [];
  const own = dialect.values && dialect.values(field, mapping, schema);
  if (own) return own;
  if (field.type === "boolean") return [{ label: "true" }, { label: "false" }];
  if (field.values) {
    return field.values.map((value) => {
      const doc = (field.docs || {})[value];
      return doc ? { label: value, info: doc } : { label: value };
    });
  }
  return [];
}

// Completions at the end of `textBefore` (line `index`'s text up to the
// cursor): `{from, options}` with `from` an offset into `textBefore`,
// `{lua: true}` in a Lua block, or null.
export function textCompletions(lines, index, textBefore, schema, dialect) {
  if (luaLinesFor(lines, dialect.luaKey).has(index)) return { lua: true };

  // A key being typed: at the start of a line, or of a list item.
  const keyMatch = /^(\s*)(-\s+)?([\w-]*)$/.exec(textBefore);
  if (keyMatch) {
    const col = keyMatch[1].length + (keyMatch[2] ? keyMatch[2].length : 0);
    const path = linePath(lines, index, keyMatch[1].length, !!keyMatch[2]);

    // An item of a list of plain values.
    const scalars = keyMatch[2] && dialect.scalarList && dialect.scalarList(pathNames(path), schema);
    if (scalars) return { from: col, options: scalars.map((o) => ({ type: "enum", ...o })) };

    const mapping = dialect.mappingAt(lines, path, schema);
    const present =
      mapping.kind === "top"
        ? topKeys(lines)
        : mapping.keys || (path.length ? {} : topKeys(lines));
    const typed = keyMatch[3];
    const options = dialect
      .fieldsOf(mapping, schema)
      .filter((f) => !(f.key in present) || f.key === typed)
      .map((f) => ({
        label: f.key,
        type: "property",
        detail: f.type,
        info: f.description,
        apply: `${f.key}: `,
      }));
    // A new list item (a dash and nothing after it yet): whole entries too.
    const fresh = keyMatch[2] && Object.keys(present).length === 0;
    const all = fresh ? [...dialect.entryTemplates(mapping, schema), ...options] : options;
    return all.length ? { from: col, options: all, fresh: !!fresh } : null;
  }

  // A value after `key: `.
  const valueMatch = /^(\s*)(-\s+)?([\w-]+)\s*:\s+(["']?)([^\s"']*)$/.exec(textBefore);
  if (valueMatch) {
    const path = linePath(lines, index, valueMatch[1].length, !!valueMatch[2]);
    const mapping = dialect.mappingAt(lines, path, schema);
    const field = dialect.fieldsOf(mapping, schema).find((f) => f.key === valueMatch[3]);
    const options = valuesOf(field, mapping, schema, dialect).map((o) => ({ type: "enum", ...o }));
    return options.length ? { from: textBefore.length - valueMatch[5].length, options } : null;
  }

  return null;
}

// The doc of the key, value or list item under column `col` of line
// `index`: `{from, to, label, detail, info}` or null; `{lua: true}` in a
// Lua block.
export function textHover(lines, index, col, schema, dialect) {
  if (luaLinesFor(lines, dialect.luaKey).has(index)) return { lua: true };

  const text = lines[index];
  const p = parseLine(text);
  if (p.blank) return null;

  const path = linePath(lines, index, p.indent, p.dash !== null);

  // An item of a list of plain values.
  if (p.item !== null && dialect.scalarList) {
    const scalars = dialect.scalarList(pathNames(path), schema);
    const found = scalars && scalars.find((o) => o.label === unquote(p.item));
    if (!found) return null;
    return { from: p.keyCol, to: p.keyCol + p.item.length, label: found.label, detail: found.detail, info: found.info };
  }

  if (!p.key) return null;
  const mapping = dialect.mappingAt(lines, path, schema);
  const keyEnd = p.keyCol + p.key.length;

  if (col >= p.keyCol && col <= keyEnd) {
    const field = dialect.fieldsOf(mapping, schema).find((f) => f.key === p.key);
    if (!field || !field.description) return null;
    return { from: p.keyCol, to: keyEnd, label: p.key, detail: field.type, info: field.description };
  }

  const valueFrom = text.indexOf(p.value, keyEnd);
  if (p.value && col >= valueFrom && dialect.valueDoc) {
    const doc = dialect.valueDoc(p.key, unquote(p.value), mapping, schema);
    if (doc) return { from: valueFrom, to: valueFrom + p.value.length, ...doc };
  }

  return null;
}
