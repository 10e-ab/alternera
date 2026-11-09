// Completion of `${…}` references in a JSON body template (a Respond
// step's Body, `language: "json_template"`). The references are the
// entries `AlterneraProxy.Plugin.Editor.TemplateSuggestions` lists, the same
// a template field's `<.suggest_input mode="template">` offers: `{value,
// label, description}`, handed to the editor as the textarea's
// `data-fields` (an entry marked `literal` is a whole field's value and has
// no place in a body). Pure functions, tested with Node's own runner:
// `node --test assets/js/lua_editor/template_completions.test.mjs`.

// What the cursor completes: `{from, query}`, `from` the place of the
// `${` a pick replaces, or null when the cursor is not in a reference.
// `explicit` (Ctrl+Space) offers the list at a cursor outside one, to be
// inserted there.
export function templateToken(before, explicit = false) {
  const match = before.match(/\$\{([^}\s"]*)$/);
  if (match) return { from: before.length - match[0].length, query: match[1] };
  return explicit ? { from: before.length, query: "" } : null;
}

// How much of the text after the cursor a pick replaces too: the rest of
// the name the cursor sits in and its closing brace (closeBrackets puts
// one there as `{` is typed), so a reference is written once.
export function restLength(after) {
  return after.match(/^[^}\s"]*\}?/)[0].length;
}

// The completion options for `entries`, each written out as `${value}`.
export function templateOptions(entries) {
  return (entries || [])
    .filter((entry) => entry && typeof entry.value === "string" && !entry.literal)
    .map((entry) => ({
      label: "${" + entry.value + "}",
      detail: entry.description || undefined,
      type: "variable",
    }));
}

// A CodeMirror completion source over `getEntries()`; `apply` writes the
// reference and moves the cursor after it.
export function templateCompletionSource(getEntries) {
  return (context) => {
    const line = context.state.doc.lineAt(context.pos);
    const before = line.text.slice(0, context.pos - line.from);
    const token = templateToken(before, context.explicit);
    if (!token) return null;

    const options = templateOptions(getEntries()).map((option) => ({
      ...option,
      apply: (view, completion, from, to) => {
        const rest = restLength(view.state.sliceDoc(to, line.to));
        const insert = completion.label;
        view.dispatch({
          changes: { from, to: to + rest, insert },
          selection: { anchor: from + insert.length },
        });
      },
    }));
    if (options.length === 0) return null;

    return { from: line.from + token.from, options, validFor: /^\$\{[^}\s"]*$/ };
  };
}
