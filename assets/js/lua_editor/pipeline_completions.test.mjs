// Tests for the Text layout's completion and hover. No test runner in
// assets/: run with Node's own,
// `node --test assets/js/lua_editor/pipeline_completions.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as C from "./pipeline_completions.js";

const schema = {
  fields: [
    { key: "name", description: "The name." },
    { key: "over_limit", description: "Body over the limit.", type: "enum", values: ["refuse", "bypass", "warn"] },
    { key: "before", description: "Runs on the request." },
    { key: "after", description: "Runs on the response." },
  ],
  node: [
    { key: "id", description: "The id." },
    { key: "plugin", description: "The plugin." },
    { key: "type", description: "A container.", type: "enum", values: ["choice", "try", "cache"] },
    { key: "on_error", description: "On failure.", type: "enum", values: ["fail", "continue"] },
    { key: "configuration", description: "Settings." },
  ],
  containers: {
    choice: [{ key: "branches", description: "Branches." }, { key: "otherwise", description: "Else." }],
    try: [{ key: "steps", description: "Body." }, { key: "catches", description: "Handlers." }],
  },
  branch: [{ key: "when", description: "Conditions." }, { key: "steps", description: "Steps." }],
  catch: [{ key: "errors", description: "Types." }, { key: "then", description: "After.", type: "enum", values: ["continue", "propagate"] }],
  parameter: [{ key: "name", description: "Name." }, { key: "kind", description: "Kind.", type: "enum", values: ["input", "inner"] }],
  plugins: [
    {
      id: "script",
      name: "Script",
      description: "Runs Lua.",
      sides: ["request", "response"],
      settings: [
        { key: "language", type: "enum", values: ["lua"], description: "The language." },
        { key: "source", type: "string", description: "The script." },
      ],
    },
    {
      id: "rewrite",
      name: "Rewrite",
      description: "Rewrites the request.",
      sides: ["request"],
      settings: [
        {
          key: "rewrites",
          type: "list",
          description: "The rewrites.",
          item: {
            tag: "type",
            variants: [
              { value: "headers", description: "Headers.", fields: [{ key: "set", type: "map", description: "Set them." }] },
              { value: "rewrite_host", description: "Host.", fields: [{ key: "target_host", type: "string", description: "The host." }] },
            ],
          },
        },
      ],
    },
    { id: "call", name: "Call", description: "Calls a pipeline.", sides: ["request", "response"], settings: [] },
    { id: "upstream", name: "Upstream", description: "The upstream.", sides: ["pivot"], settings: [] },
  ],
  conditions: [{ type: "method", operators: ["equals", "in"], keys: { value: "The method." } }],
  error_types: [{ type: "timeout", description: "Too slow." }, { type: "crashed", description: "Raised." }],
  pipelines: ["auth-check", "shared"],
};

const text = `name: orders
before:
  - id: shape
    plugin: script
    configuration:
      language: lua
      source: |
        local x = 1
        if x then
          return req.body
        end
  - id: pick
    type: choice
    branches:
      - when:
          - type: method
            operator: equals
        steps:
          - id: fix
            plugin: rewrite
            configuration:
              rewrites:
                - type: rewrite_host
                  target_host: x
after: []
`;
const lines = text.split("\n");
const at = (needle) => lines.findIndex((l) => l.includes(needle));
const labels = (result) => result.options.map((o) => o.label);

// Completions on line `needle` once its text is replaced by `typed`.
function complete(needle, typed) {
  const index = at(needle);
  const edited = [...lines];
  edited[index] = typed;
  return C.pipelineCompletions(edited, index, typed, schema);
}

test("a source block's lines are Lua, nested ones and blank ones included", () => {
  const lua = C.luaLines(lines);
  assert.ok(lua.has(at("local x = 1")));
  assert.ok(lua.has(at("return req.body")));
  assert.ok(lua.has(at("        end")));
  assert.ok(!lua.has(at("source: |")));
  assert.ok(!lua.has(at("- id: pick")));
  assert.deepEqual(C.pipelineCompletions(lines, at("return req.body"), "          ret", schema), { lua: true });
});

test("the path to a key: the keys and list items above it", () => {
  const path = C.yamlPath(lines, at("target_host"), 18);
  const names = path.map((s) => (s.item ? "[]" : s.key));
  assert.deepEqual(names, ["before", "[]", "branches", "[]", "steps", "[]", "configuration", "rewrites", "[]"]);
});

test("top-level keys, without the ones the text has", () => {
  const result = complete("after: []", "ov");
  assert.equal(result.from, 0);
  assert.deepEqual(labels(result), ["over_limit", "after"]);
  assert.equal(result.options[0].apply, "over_limit: ");
});

// Completions on a line inserted after line `needle`, holding `typed`.
function completeAfter(needle, typed) {
  const index = at(needle) + 1;
  const edited = [...lines];
  edited.splice(index, 0, typed);
  return C.pipelineCompletions(edited, index, typed, schema);
}

test("a node's keys follow its type", () => {
  const result = completeAfter("    type: choice", "    ");
  // A choice's keys, but not its branches, which it has.
  assert.ok(labels(result).includes("otherwise"));
  assert.ok(!labels(result).includes("branches"));
  assert.ok(!labels(result).includes("steps"));
  assert.ok(!labels(result).includes("type"));
  assert.ok(!labels(result).includes("id"));
});

test("plugin ids for the section's side", () => {
  const before = complete("    plugin: script", "    plugin: ");
  assert.deepEqual(labels(before), ["script", "rewrite", "call"]);
  assert.equal(before.from, "    plugin: ".length);

  const edited = [...lines];
  const index = edited.length - 2;
  edited[index] = "after:";
  edited.splice(index + 1, 0, "  - plugin: up");
  const after = C.pipelineCompletions(edited, index + 1, "  - plugin: up", schema);
  assert.deepEqual(labels(after), ["script", "call"]);
});

test("a step's settings in its configuration, and their values", () => {
  // Not the settings it has: language, and source on the line typed over.
  assert.deepEqual(labels(complete("      source: |", "      so")), ["source"]);
  assert.deepEqual(labels(complete("      language: lua", "      language: ")), ["lua"]);
});

test("a list item's fields by its variant", () => {
  const result = complete("target_host: x", "                  ");
  assert.deepEqual(labels(result), ["target_host"]);
  const tags = complete("- type: rewrite_host", "                - type: ");
  assert.deepEqual(labels(tags), ["headers", "rewrite_host"]);
  assert.equal(tags.options[0].info, "Headers.");
});

test("a condition's keys and operators by its type", () => {
  assert.deepEqual(labels(complete("operator: equals", "            operator: ")), ["equals", "in"]);
  assert.deepEqual(labels(complete("operator: equals", "            ")), ["negate", "operator", "value"]);
});

test("a Call step's pipeline_name takes the tenant's pipeline names", () => {
  const edited = [...lines];
  const index = at("plugin: rewrite");
  edited[index] = "            plugin: call";
  edited[index + 2] = "              pipeline_name: ";
  const result = C.pipelineCompletions(edited, index + 2, "              pipeline_name: ", schema);
  assert.deepEqual(labels(result), ["auth-check", "shared"]);
});

test("a catch's errors list takes the error types", () => {
  const catchText = ["name: x", "before:", "  - type: try", "    catches:", "      - errors:", "          - ti"];
  const result = C.pipelineCompletions(catchText, 5, "          - ti", schema);
  assert.deepEqual(labels(result), ["timeout", "crashed"]);
  assert.equal(result.from, 12);
});

test("hover: a key's description, a plugin's, an error type's", () => {
  const key = C.pipelineHover(lines, at("    plugin: script"), 5, schema);
  assert.equal(key.info, "The plugin.");
  assert.deepEqual([key.from, key.to], [4, 10]);

  const plugin = C.pipelineHover(lines, at("    plugin: script"), 14, schema);
  assert.equal(plugin.label, "Script");
  assert.equal(plugin.info, "Runs Lua.");

  const setting = C.pipelineHover(lines, at("target_host: x"), 20, schema);
  assert.equal(setting.info, "The host.");

  const catchText = ["before:", "  - type: try", "    catches:", "      - errors:", "          - timeout"];
  assert.equal(C.pipelineHover(catchText, 4, 13, schema).info, "Too slow.");

  assert.deepEqual(C.pipelineHover(lines, at("local x = 1"), 9, schema), { lua: true });
  assert.equal(C.pipelineHover(lines, at("id: shape"), 12, schema), null);
});

test("a new list item offers whole entries, a step for each plugin of the section", () => {
  const params = ["name: x", "parameters:", "  - "];
  const result = C.pipelineCompletions(params, 2, "  - ", schema);
  assert.equal(result.fresh, true);
  const parameter = result.options.find((o) => o.label === "parameter");
  assert.equal(parameter.snippet, "name: ${name}\n  type: ${text}\n  kind: ${input}\n  required: ${false}");
  // The keys too, after the entries.
  assert.ok(labels(result).includes("kind"));

  const steps = C.pipelineCompletions(["before:", "  - "], 1, "  - ", schema);
  const names = labels(steps);
  assert.ok(names.includes("script step"));
  assert.ok(!names.includes("upstream step"));
  assert.ok(names.includes("choice"));
  assert.equal(
    steps.options.find((o) => o.label === "rewrite step").snippet,
    "id: ${rewrite}\n  plugin: rewrite\n  configuration: {}",
  );

  const conditions = C.pipelineCompletions(["conditions:", "  - "], 1, "  - ", schema);
  assert.equal(conditions.options[0].snippet, "type: method\n  operator: ${equals}\n  value: ${}");

  // An item that has keys already gets keys alone.
  const started = C.pipelineCompletions(["parameters:", "  - name: a", "    "], 2, "    ", schema);
  assert.ok(!started.fresh);
  assert.ok(!labels(started).includes("parameter"));
});

test("a new item below a sibling is an item of its own", () => {
  const params = ["parameters:", "  - name: region", "    kind: input", "  - "];
  const result = C.pipelineCompletions(params, 3, "  - ", schema);
  assert.equal(result.fresh, true);
  assert.ok(labels(result).includes("parameter"));
  // The sibling's keys are not this item's.
  assert.ok(labels(result).includes("kind"));

  const steps = ["before:", "  - id: a", "    plugin: script", "  - plugin: "];
  assert.ok(labels(C.pipelineCompletions(steps, 3, "  - plugin: ", schema)).includes("rewrite"));
  assert.equal(C.pipelineHover(steps, 3, 5, schema).info, "The plugin.");
});

test("an around container's configuration is its plugin's settings; a For each names its type", () => {
  const around = {
    ...schema,
    containers: { ...schema.containers, around: [{ key: "plugin", description: "Its plugin." }, { key: "steps", description: "Steps." }] },
    around: { throttle: [{ key: "name", description: "Shared name." }, { key: "calls", description: "Calls." }] },
    plugins: [...schema.plugins, { id: "for_each", name: "For each", description: "Loops.", sides: ["request"], settings: [{ key: "each", description: "The list." }] }],
  };
  const guard = ["before:", "  - id: t", "    type: around", "    plugin: throttle", "    configuration:", "      "];
  assert.deepEqual(labels(C.pipelineCompletions(guard, 5, "      ", around)), ["name", "calls"]);
  const plugins = ["before:", "  - id: t", "    type: around", "    plugin: "];
  assert.deepEqual(labels(C.pipelineCompletions(plugins, 3, "    plugin: ", around)), ["throttle"]);

  const loop = ["before:", "  - id: l", "    type: for_each", "    configuration:", "      "];
  assert.deepEqual(labels(C.pipelineCompletions(loop, 4, "      ", around)), ["each"]);
  const steps = C.pipelineCompletions(["before:", "  - "], 1, "  - ", around);
  assert.equal(
    steps.options.find((o) => o.label === "for_each step").snippet,
    "id: ${for_each}\n  type: for_each\n  configuration: {}",
  );
});
