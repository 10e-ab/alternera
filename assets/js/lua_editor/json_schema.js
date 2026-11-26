// The code editor's `json_schema` language (lua_editor.js): JSON's
// colouring, and what json_schema_core.js knows as CodeMirror completion,
// hover docs and lint marks. `getNames()` is the tenant's stored schemas
// (the textarea's data-fields, which the server keeps current), the name
// this one is saved under among them.
import { hoverTooltip } from "@codemirror/view";
import { linter } from "@codemirror/lint";
import { autocompletion } from "@codemirror/autocomplete";
import { completions, hoverAt, lint, parse } from "./json_schema_core";
import { completionInfoPosition } from "./completion_info";

export function jsonSchemaExtensions(getNames, docTooltip) {
  // The last text that parsed: "required" and local references read it
  // while the text in between is half typed. Completion and the linter
  // both bring it up to date.
  let lastTree = null;
  const treeOf = (text) => {
    const { tree } = parse(text);
    if (tree) lastTree = tree;
    return lastTree;
  };

  const source = (context) => {
    const text = context.state.doc.toString();
    const result = completions(text, context.pos, { names: getNames(), tree: treeOf(text) });
    if (!result) return null;
    // A list opens by itself in quotes (a key or a text value being
    // typed) or after a key's colon; elsewhere, after a comma say, it
    // waits for Ctrl-Space rather than cover the next line.
    if (!context.explicit && !result.quoted && result.from === context.pos) {
      const before = text.slice(0, context.pos).trimEnd();
      if (!before.endsWith(":")) return null;
    }
    return {
      from: result.from,
      to: result.to,
      options: result.options,
      validFor: /^[\w$./:#-]*$/,
    };
  };

  return [
    autocompletion({ positionInfo: completionInfoPosition, override: [source], activateOnTyping: true }),
    hoverTooltip((view, pos) => {
      const doc = hoverAt(view.state.doc.toString(), pos);
      if (!doc) return null;
      // docTooltip places by the line's offset; the doc's from/to are the
      // document's.
      const line = view.state.doc.lineAt(doc.from);
      return docTooltip(line.from, { ...doc, from: doc.from - line.from, to: doc.to - line.from, type: "keyword" });
    }),
    linter(
      (view) => {
        const text = view.state.doc.toString();
        // The linter runs after every pause in typing, so it keeps the
        // last text that parsed for completion, too.
        treeOf(text);
        const names = getNames();
        return lint(text, { names: names.length ? names : null });
      },
      { delay: 300 },
    ),
  ];
}
