// What the flow's Text layout (PipelinesLive.Editor.TextMode) offers while
// a pipeline is edited as YAML: the pipeline dialect of the Text layouts'
// shared core (yaml_text.js), as plain data, so it reads (and is tested,
// pipeline_completions.test.mjs) on its own. lua_editor.js turns the
// results into CodeMirror completions and hover tooltips.
//
// `schema` is what the server sends (`TextMode.schema/1`): the pipeline's
// own fields, a node's, each container's, a branch's and a catch's keys,
// the plugins with their settings (`Pipelines.Catalogue`), the condition
// types, the error types and the tenant's pipeline names. Inside a
// Script step's `source: |` block the Lua editor's own completions and
// docs apply instead.

import {
  blockKey,
  childKeys,
  conditionFields,
  conditionTemplates,
  entry,
  itemKeys,
  luaLinesFor,
  pathNames,
  textCompletions,
  textHover,
  unquote,
} from "./yaml_text.js";

export { parseLine, yamlPath } from "./yaml_text.js";

// A `source:` key opening a block scalar: a Script step's Lua.
export const LUA_KEY = blockKey("source");

// The indices of the lines that hold a Script step's Lua.
export const luaLines = (lines) => luaLinesFor(lines, LUA_KEY);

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

// What holds a key at `path`: `{kind, ...}` where kind is "top", "node",
// "branch", "catch", "condition", "parameter", "plugin" (a step's
// configuration), "item" (a list item of a plugin setting) or null.
export function mappingAt(lines, path, schema) {
  const names = pathNames(path);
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

// The plugin of the step whose `configuration` is at `path[conf]`: its
// `plugin`, or its `type` for a step of the language (`for_each`); an
// around container's settings are its plugin's container settings.
function pluginOf(lines, path, conf, schema) {
  const owner = path[conf - 1];
  if (!owner || !owner.item) return null;
  const keys = itemKeys(lines, owner.line);
  const type = unquote(keys.type);
  const id = unquote(keys.plugin);
  if (type === "around") {
    const settings = (schema.around || {})[id];
    return settings ? { id, name: id, settings } : null;
  }
  return (schema.plugins || []).find((p) => p.id === (id || type)) || null;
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

// The values of a field this dialect knows better than the field's own:
// a plugin for a step's `plugin:`, a pipeline for a Call step's name.
function values(field, mapping, schema) {
  if (field.key === "plugin" && mapping.kind === "node" && unquote(mapping.keys.type) === "around") {
    return Object.keys(schema.around || {}).map((id) => ({ label: id, info: "Runs the container's steps in it." }));
  }
  if (field.key === "plugin" && mapping.kind === "node") {
    const sides = SECTION_SIDES[mapping.section];
    return (schema.plugins || [])
      .filter((p) => !sides || (p.sides || []).some((s) => sides.includes(s)))
      .map((p) => ({ label: p.id, detail: p.name, info: p.description }));
  }
  if (field.type === "pipeline") {
    return (schema.pipelines || []).map((name) => ({ label: name, info: "A pipeline of this tenant." }));
  }
  return null;
}

// Whole entries for a new list item, as snippets (`snippet`: CodeMirror's
// template, `${…}` a field Tab moves through; its lines after the first
// are indented by the item's line, so they carry the dash's two columns).
export function entryTemplates(mapping, schema) {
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
        .map((p) => entry(`${p.id} step`, p.name, stepSnippet(p.id), p.description));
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
        entry(
          "cache",
          "key, ttl, steps",
          "id: ${cache}\n  type: around\n  plugin: response_cache\n  configuration:\n    ttl: ${60}\n  steps: []",
          "Stores its steps' result and replays it.",
        ),
      ];
    }

    case "branch":
      return [entry("branch", "when, steps", "when: [${}]\n  steps: []", "Runs when its conditions hold.")];

    case "catch":
      return [entry("catch", "errors, steps, then", "errors: [${}]\n  steps: []\n  then: ${continue}", "Handles errors of the given types.")];

    case "condition":
      return conditionTemplates(schema);

    default:
      return [];
  }
}

// A new step of `id`: a plugin's step, or a step of the language itself,
// which names its `type` (Continue and Upstream with no configuration).
const TYPED_STEPS = ["for_each", "continue", "upstream"];

function stepSnippet(id) {
  if (id === "continue" || id === "upstream") return `id: \${${id}}\n  type: ${id}`;
  const kind = TYPED_STEPS.includes(id) ? "type" : "plugin";
  return `id: \${${id}}\n  ${kind}: ${id}\n  configuration: {}`;
}

// An error type in a catch's errors list.
function scalarList(names, schema) {
  if (names[names.length - 2] !== "errors") return null;
  return (schema.error_types || []).map((e) => ({ label: e.type, detail: "error type", info: e.description }));
}

// A plugin's id after `plugin:`.
function valueDoc(key, value, mapping, schema) {
  if (key !== "plugin" || mapping.kind !== "node") return null;
  const plugin = (schema.plugins || []).find((x) => x.id === value);
  return plugin ? { label: plugin.name, detail: plugin.id, info: plugin.description } : null;
}

export const PIPELINE = { luaKey: LUA_KEY, mappingAt, fieldsOf, values, entryTemplates, scalarList, valueDoc };

// Completions at the end of `textBefore` (line `index`'s text up to the
// cursor): `{from, options}` with `from` an offset into `textBefore`,
// `{lua: true}` in a Script step's source, or null.
export const pipelineCompletions = (lines, index, textBefore, schema) =>
  textCompletions(lines, index, textBefore, schema, PIPELINE);

// The doc of the key, plugin id or error type under column `col` of line
// `index`: `{from, to, label, detail, info}` or null; `{lua: true}` in a
// Script step's source.
export const pipelineHover = (lines, index, col, schema) => textHover(lines, index, col, schema, PIPELINE);
