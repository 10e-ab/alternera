// The code editor's `json_schema_yaml` language (lua_editor.js): YAML's
// colouring, and what json_schema_yaml_core.js knows as CodeMirror
// completion, hover docs and lint marks. `getNames()` is the tenant's
// stored schemas (the textarea's data-fields, which the server keeps
// current), the name this one is saved under among them. `getServerMarks()`
// is the server's word on the text (YAML that does not read, pushed as
// "lua_editor:diagnostics"), drawn with the linter's own marks so that
// neither wipes the other; `forceLinting` redraws them when it changes.
import { hoverTooltip } from "@codemirror/view";
import { linter } from "@codemirror/lint";
import { autocompletion } from "@codemirror/autocomplete";
import { completions, hoverAt, lint } from "./json_schema_yaml_core";
import { completionInfoPosition } from "./completion_info";

export function jsonSchemaYamlExtensions(getNames, docTooltip, getServerMarks) {
  const source = (context) => {
    const text = context.state.doc.toString();
    const result = completions(text, context.pos, { names: getNames() });
    if (!result) return null;
    // A list opens by itself once a word is begun, after a key's colon or
    // a new list item's dash; elsewhere it waits for Ctrl-Space.
    if (!context.explicit && result.from === context.pos) {
      const line = context.state.doc.lineAt(context.pos);
      const before = line.text.slice(0, context.pos - line.from);
      if (!/(?::|^\s*-)\s$/.test(before)) return null;
    }
    return { from: result.from, to: result.to, options: result.options, validFor: /^["']?[\w$./:#-]*$/ };
  };

  return [
    autocompletion({ positionInfo: completionInfoPosition, override: [source], activateOnTyping: true }),
    hoverTooltip((view, pos) => {
      const doc = hoverAt(view.state.doc.toString(), pos);
      if (!doc) return null;
      const line = view.state.doc.lineAt(doc.from);
      return docTooltip(line.from, { ...doc, from: doc.from - line.from, to: doc.to - line.from, type: "keyword" });
    }),
    linter(
      (view) => {
        const names = getNames();
        const own = lint(view.state.doc.toString(), { names: names.length ? names : null });
        return [...getServerMarks(view.state.doc), ...own];
      },
      { delay: 300 },
    ),
  ];
}
