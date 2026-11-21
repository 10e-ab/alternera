// Languages a plugin brings to the code editor (lua_editor.js), for a
// `data-language` the editor does not know itself: the language steps on
// the WebAssembly framework ("javascript", "lua54") register theirs, and a
// language plugin from outside the repository does the same.
//
// A plugin registers from a colocated hook in its package, at the module's
// top level, so it is in place on every page before any editor opens (the
// proxy imports every package's hooks into app.js):
//
//     import { lua54 } from "./lua54_mode.js";
//     const modes = (window.AlterneraProxyEditorModes ||= {});
//     modes.lua54 = { parser: lua54, formatSyntax: "lua54" };
//
// `parser` is a CodeMirror stream parser: a plain object with `token(stream,
// state)` and optionally `startState`, `copyState`, `indent`, `blankLine`,
// `name` and `languageData`. The plugin ships it in its own package: a hook
// cannot import the proxy's npm packages (esbuild does not look in
// assets/node_modules for a package's hooks), and a plugin depends on
// nothing of the proxy. CodeMirror's legacy modes are such objects and
// import nothing, so one copied into a package (MIT licensed, its notice
// kept) works as it is and brings no CodeMirror into app.js.
// `formatSyntax`, optional, is what the Format button's worker is told
// (the worker is the step editor's `data-format-worker-src`): "lua54" for the
// Lua formatter's Lua 5.4; the JavaScript worker ignores it. Without it, and
// without a worker URL, Format is not offered for the language.
//
// The editor's own languages ("lua", "yaml", "json_template", …) are looked up
// first, so a registration cannot change Script's editor or any other.

// The registration for `language`, checked, or null: {parser, formatSyntax}.
export function registeredMode(language, registry = globalThis.AlterneraProxyEditorModes) {
  if (!language || !registry || typeof registry !== "object") return null;
  if (!Object.prototype.hasOwnProperty.call(registry, language)) return null;

  const entry = registry[language];
  const parser = entry && entry.parser;
  if (!parser || typeof parser.token !== "function") {
    console.error(`LuaEditor: the registered language "${language}" has no parser with a token function`);
    return null;
  }

  const formatSyntax = typeof entry.formatSyntax === "string" ? entry.formatSyntax : null;
  return { parser, formatSyntax };
}
