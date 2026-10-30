// What the flow's Text layout (PipelinesLive.Editor.TextMode) offers while
// a pipeline is edited as YAML, as plain data: no CodeMirror imports, so
// it reads (and is tested, pipeline_completions.test.mjs) on its own.
// lua_editor.js turns the results into CodeMirror completions and hover
// tooltips.
//
// `schema` is what the server sends (`TextMode.schema/1`): the pipeline's
// own fields, a node's, each container's, a branch's and a catch's keys,
// the plugins with their settings (`Pipelines.Catalogue`), the condition
// types, the error types and the tenant's pipeline names.
//
// Where the cursor is comes from the text's indentation alone
// (`yamlPath`): the keys and list items above it, outermost first, so a
// half-typed text that YAML cannot read still has a place. Inside a
// Script step's `source: |` block (`luaLines`) the Lua editor's own
// completions and docs apply instead.

// A `source:` key opening a block scalar: a Script step's Lua.
export const LUA_KEY = /^\s*(?:-\s+)?source\s*:\s*[|>][-+0-9]*\s*(?:#.*)?$/;

const SECTIONS = ["before", "implementation", "after", "on_error"];
const NODE_LISTS = ["steps", "otherwise"];
const CONDITION_LISTS = ["conditions", "when", "skip_lookup_when", "store_when"];

// The side a section's plugins stand on (`Catalogue`'s `sides`).
const SECTION_SIDES = {
  before: ["request"],
  implementation: ["pivot", "request"],
  after: ["response"],
  on_error: ["on_error"],
};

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

// The indices of the lines that hold Lua: each one under a `source: |`
// key indented deeper than it, blank lines included, as the colouring
// (pipeline_yaml.js) reads them.
export function luaLines(lines) {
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
    } else if (LUA_KEY.test(text)) {
      pendingCol = indent;
    }
  });

  return out;
}

// The keys and list items that hold a key at column `col` on line
// `index`, outermost first: `{key, line}` for a key, `{item: true, line}`
// for a list item (its dash's line).
export function yamlPath(lines, index, col) {
  const path = [];
  let at = col;

  for (let i = index - 1; i >= 0 && at > 0; i -= 1) {
    const p = parseLine(lines[i]);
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
function linePath(lines, index, indent, dash) {
  if (!dash) return yamlPath(lines, index, indent);
  return [...yamlPath(lines, index, indent), { item: true, line: index }];
}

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
function childKeys(lines, line) {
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
function topKeys(lines) {
  const keys = {};
  for (const text of lines) {
    const p = parseLine(text);
    if (!p.blank && p.indent === 0 && p.dash === null && p.key) keys[p.key] = p.value;
  }
  return keys;
}

// A value as typed: quotes taken off.
function unquote(value) {
  if (!value) return value;
  const m = /^(["'])(.*)\1$/.exec(value);
  return m ? m[2] : value;
}

// What holds a key at `path`: `{kind, ...}` where kind is "top", "node",
// "branch", "catch", "condition", "parameter", "plugin" (a step's
// configuration), "item" (a list item of a plugin setting) or null.
export function mappingAt(lines, path, schema) {
  const names = path.map((s) => (s.item ? "[]" : s.key));
  const last = names[names.length - 1];
  const parent = names[names.length - 2];
  const section = SECTIONS.includes(names[0]) ? names[0] : null;

  if (names.length === 0) return { kind: "top" };

  if (last === "[]") {
    const keys = itemKeys(lines, path[path.length - 1].line);

    if ((names.length === 2 && section) || NODE_LISTS.includes(parent)) {
      return { kind: "node", keys, section };
    }
    if (parent === "branches") return { kind: "branch", keys, section };
    if (parent === "catches") return { kind: "catch", keys, section };
    if (CONDITION_LISTS.includes(parent)) return { kind: "condition", keys };
    if (names.length === 2 && (parent === "parameters" || parent === "context")) {
      return { kind: "parameter", keys, list: parent };
    }

    // A list item of a plugin setting: `configuration: <setting>: - …`.
    const conf = names.lastIndexOf("configuration");
    if (conf >= 0 && conf === names.length - 3) {
      const plugin = pluginOf(lines, path, conf, schema);
      const field = plugin && (plugin.settings || []).find((f) => f.key === parent);
      if (field && field.item && typeof field.item === "object") {
        return { kind: "item", keys, field, plugin };
      }
    }
    return { kind: null };
  }

  if (last === "configuration") {
    const plugin = pluginOf(lines, path, names.length - 1, schema);
    const keys = childKeys(lines, path[path.length - 1].line);
    return plugin ? { kind: "plugin", plugin, keys } : { kind: null };
  }

  return { kind: null };
}

// The plugin of the step whose `configuration` is at `path[conf]`.
function pluginOf(lines, path, conf, schema) {
  const owner = path[conf - 1];
  if (!owner || !owner.item) return null;
  const id = unquote(itemKeys(lines, owner.line).plugin);
  return (schema.plugins || []).find((p) => p.id === id) || null;
}

// The fields a mapping may hold: `{key, description, values, type}`.
export function fieldsOf(mapping, schema) {
  switch (mapping.kind) {
    case "top":
      return schema.fields || [];
    case "node": {
      const type = unquote(mapping.keys.type);
      const container = type && (schema.containers || {})[type];
      return [...(schema.node || []), ...(container || [])];
    }
    case "branch":
      return schema.branch || [];
    case "catch":
      return schema.catch || [];
    case "parameter":
      return mapping.list === "context"
        ? (schema.parameter || []).filter((f) => !["kind", "required", "default"].includes(f.key))
        : schema.parameter || [];
    case "condition":
      return conditionFields(unquote(mapping.keys.type), schema);
    case "plugin":
      return (mapping.plugin.settings || []).concat(callNameField(mapping.plugin));
    case "item":
      return itemFields(mapping.field.item, mapping.keys);
    default:
      return [];
  }
}

// A Call step names the pipeline it calls beside its id, as the export
// writes it.
function callNameField(plugin) {
  if (plugin.id !== "call") return [];
  return [{ key: "pipeline_name", type: "pipeline", description: "The pipeline it calls, by name; read back as its pipeline_id." }];
}

// A list item's fields: its own, or its variant's by the tag it names.
function itemFields(item, keys) {
  if (item.fields) return item.fields;
  if (!item.variants) return [];
  const tag = unquote(keys[item.tag]);
  const variant = item.variants.find((v) => v.value === tag);
  const tagField = {
    key: item.tag,
    type: "enum",
    values: item.variants.map((v) => v.value),
    docs: Object.fromEntries(item.variants.map((v) => [v.value, v.description])),
    description: "Which kind of entry this is.",
  };
  return [tagField, ...(variant ? variant.fields : [])];
}

function conditionFields(type, schema) {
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

// The values a field takes, for completion: `{label, info}`.
function valuesOf(field, mapping, schema) {
  if (!field) return [];
  if (field.key === "plugin" && mapping.kind === "node") {
    const sides = SECTION_SIDES[mapping.section];
    return (schema.plugins || [])
      .filter((p) => !sides || (p.sides || []).some((s) => sides.includes(s)))
      .map((p) => ({ label: p.id, detail: p.name, info: p.description }));
  }
  if (field.type === "pipeline") {
    return (schema.pipelines || []).map((name) => ({ label: name, info: "A pipeline of this tenant." }));
  }
  if (field.type === "boolean") return [{ label: "true" }, { label: "false" }];
  if (field.values) {
    return field.values.map((value) => {
      const doc = (field.docs || {})[value];
      return doc ? { label: value, info: doc } : { label: value };
    });
  }
  return [];
}

// Whole entries for a new list item, as snippets (`snippet`: CodeMirror's
// template, `${…}` a field Tab moves through; its lines after the first
// are indented by the item's line, so they carry the dash's two columns).
export function entryTemplates(mapping, schema) {
  const entry = (label, detail, snippet, info) => ({ label, detail, snippet, info, type: "text", boost: 1 });

  switch (mapping.kind) {
    case "parameter":
      return mapping.list === "context"
        ? [entry("context entry", "name, type", "name: ${name}\n  type: ${text}", "A context value this pipeline owns.")]
        : [
            entry(
              "parameter",
              "name, type, kind, required",
              "name: ${name}\n  type: ${text}\n  kind: ${input}\n  required: ${false}",
              "A parameter a caller passes.",
            ),
          ];

    case "node": {
      const sides = SECTION_SIDES[mapping.section];
      const steps = (schema.plugins || [])
        .filter((p) => !sides || (p.sides || []).some((s) => sides.includes(s)))
        .map((p) => entry(`${p.id} step`, p.name, `id: \${${p.id}}\n  plugin: ${p.id}\n  configuration: {}`, p.description));
      return [
        ...steps,
        entry(
          "choice",
          "branches, otherwise",
          "id: ${choice}\n  type: choice\n  branches:\n    - when: []\n      steps: []\n  otherwise: []",
          "Runs the first branch whose conditions hold.",
        ),
        entry(
          "try",
          "steps, catches",
          "id: ${try}\n  type: try\n  steps: []\n  catches:\n    - errors: []\n      steps: []\n      then: continue",
          "Handles the errors of its steps.",
        ),
        entry("cache", "key, ttl, steps", "id: ${cache}\n  type: cache\n  ttl: ${60}\n  steps: []", "Stores its steps' result and replays it."),
      ];
    }

    case "branch":
      return [entry("branch", "when, steps", "when: [${}]\n  steps: []", "Runs when its conditions hold.")];

    case "catch":
      return [entry("catch", "errors, steps, then", "errors: [${}]\n  steps: []\n  then: ${continue}", "Handles errors of the given types.")];

    case "condition":
      return (schema.conditions || []).map((c) => {
        const keys = Object.keys(c.keys || {});
        const operator = c.operators && c.operators.length ? `\n  operator: \${${c.operators[0]}}` : "";
        const rest = keys.map((k) => `\n  ${k}: \${}`).join("");
        return entry(`${c.type} condition`, keys.join(", "), `type: ${c.type}${operator}${rest}`, Object.values(c.keys || {})[0]);
      });

    default:
      return [];
  }
}

// Completions at the end of `textBefore` (line `index`'s text up to the
// cursor): `{from, options}` with `from` an offset into `textBefore`,
// `{lua: true}` in a Script step's source, or null.
export function pipelineCompletions(lines, index, textBefore, schema) {
  if (luaLines(lines).has(index)) return { lua: true };

  // A key being typed: at the start of a line, or of a list item.
  const keyMatch = /^(\s*)(-\s+)?([\w-]*)$/.exec(textBefore);
  if (keyMatch) {
    const col = keyMatch[1].length + (keyMatch[2] ? keyMatch[2].length : 0);
    const path = linePath(lines, index, keyMatch[1].length, !!keyMatch[2]);

    // An error type in a catch's errors list.
    const names = path.map((s) => (s.item ? "[]" : s.key));
    if (keyMatch[2] && names[names.length - 2] === "errors") {
      return {
        from: col,
        options: (schema.error_types || []).map((e) => ({ label: e.type, type: "enum", info: e.description })),
      };
    }

    const mapping = mappingAt(lines, path, schema);
    const present =
      mapping.kind === "top"
        ? topKeys(lines)
        : mapping.keys || (path.length ? {} : topKeys(lines));
    const typed = keyMatch[3];
    const options = fieldsOf(mapping, schema)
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
    const all = fresh ? [...entryTemplates(mapping, schema), ...options] : options;
    return all.length ? { from: col, options: all, fresh: !!fresh } : null;
  }

  // A value after `key: `.
  const valueMatch = /^(\s*)(-\s+)?([\w-]+)\s*:\s+(["']?)([^\s"']*)$/.exec(textBefore);
  if (valueMatch) {
    const path = linePath(lines, index, valueMatch[1].length, !!valueMatch[2]);
    const mapping = mappingAt(lines, path, schema);
    const field = fieldsOf(mapping, schema).find((f) => f.key === valueMatch[3]);
    const options = valuesOf(field, mapping, schema).map((o) => ({ type: "enum", ...o }));
    return options.length ? { from: textBefore.length - valueMatch[5].length, options } : null;
  }

  return null;
}

// The doc of the key, plugin id or error type under column `col` of line
// `index`: `{from, to, label, detail, info}` or null; `{lua: true}` in a
// Script step's source.
export function pipelineHover(lines, index, col, schema) {
  if (luaLines(lines).has(index)) return { lua: true };

  const text = lines[index];
  const p = parseLine(text);
  if (p.blank) return null;

  const path = linePath(lines, index, p.indent, p.dash !== null);
  const names = path.map((s) => (s.item ? "[]" : s.key));

  // An error type in a catch's errors list.
  if (p.item !== null && names[names.length - 2] === "errors") {
    const error = (schema.error_types || []).find((e) => e.type === unquote(p.item));
    if (!error) return null;
    return { from: p.keyCol, to: p.keyCol + p.item.length, label: error.type, detail: "error type", info: error.description };
  }

  if (!p.key) return null;
  const mapping = mappingAt(lines, path, schema);
  const keyEnd = p.keyCol + p.key.length;

  if (col >= p.keyCol && col <= keyEnd) {
    const field = fieldsOf(mapping, schema).find((f) => f.key === p.key);
    if (!field || !field.description) return null;
    return { from: p.keyCol, to: keyEnd, label: p.key, detail: field.type, info: field.description };
  }

  // A plugin's id after `plugin:`.
  const valueFrom = text.indexOf(p.value, keyEnd);
  if (p.key === "plugin" && mapping.kind === "node" && p.value && col >= valueFrom) {
    const plugin = (schema.plugins || []).find((x) => x.id === unquote(p.value));
    if (!plugin) return null;
    return { from: valueFrom, to: valueFrom + p.value.length, label: plugin.name, detail: plugin.id, info: plugin.description };
  }

  return null;
}
