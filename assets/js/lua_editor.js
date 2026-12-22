// Separate esbuild entry (profile :lua_editor): the CodeMirror 6 editor
// for the Script step's Lua source, for a template that builds a JSON
// body (a Respond step's Body: `language: "json_template"`), and for a
// whole pipeline or test as YAML (the Text layouts: `language:
// "pipeline_yaml"` or `"test_yaml"`, hooks/yaml_text.js), and for a Camel
// step's routes written here (`"camel_yaml"`, on the same hook). CodeMirror is
// ~120 KB gzipped, so it is not bundled into app.js; the LuaEditor hook
// (hooks/lua_editor.js) injects this script the first time an editor
// mounts. It publishes `window.AlterneraLuaEditor.create` for the hook,
// and `createMarkdown` (lua_editor/markdown_editor.js) for the long texts
// of the work module edited in place (hooks/prose_edit.js).
//
// The editor is a view of the hook's textarea, which stays the source of
// truth for the form: see hooks/lua_editor.js for the sync model.
import { EditorState, Compartment, Annotation, StateField, StateEffect, Prec } from "@codemirror/state";
import {
  EditorView,
  keymap,
  lineNumbers,
  highlightActiveLine,
  highlightActiveLineGutter,
  highlightSpecialChars,
  drawSelection,
  hoverTooltip,
  tooltips,
  Decoration,
  MatchDecorator,
  ViewPlugin,
  WidgetType,
} from "@codemirror/view";
import {
  StreamLanguage,
  syntaxHighlighting,
  HighlightStyle,
  indentOnInput,
  bracketMatching,
  syntaxTree,
} from "@codemirror/language";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import {
  autocompletion,
  closeBrackets,
  closeBracketsKeymap,
  completionKeymap,
  acceptCompletion,
  snippetCompletion,
  startCompletion,
} from "@codemirror/autocomplete";
import { setDiagnostics, lintGutter, forceLinting } from "@codemirror/lint";
import { tags } from "@lezer/highlight";
import { lua } from "@codemirror/legacy-modes/mode/lua";
import { json } from "@codemirror/legacy-modes/mode/javascript";
import { yaml } from "@codemirror/legacy-modes/mode/yaml";
import { luaCompletions, luaHover, buildFieldTree, SNIPPETS } from "./lua_editor/completions";
import { pipelineYaml, testYaml } from "./lua_editor/pipeline_yaml";
import { pipelineCompletions, pipelineHover } from "./lua_editor/pipeline_completions";
import { testCompletions, testHover } from "./lua_editor/test_completions";
import { camelCompletions, camelHover } from "./lua_editor/camel_completions";
import { templateCompletionSource } from "./lua_editor/template_completions";
import { openapiCompletionSource } from "./lua_editor/openapi_completions";
import { completions as openapiCompletions, hoverAt as openapiHoverAt } from "./lua_editor/openapi_core";
import { jsonSchemaExtensions } from "./lua_editor/json_schema";
import { jsonSchemaYamlExtensions } from "./lua_editor/json_schema_yaml";
import { pastedJson, pasteEdit } from "./lua_editor/paste_json";
import { findExtension, find as findInView } from "./lua_editor/find";
import { registeredMode } from "./lua_editor/registered_modes";
import { completionInfoPosition } from "./lua_editor/completion_info";
import { createMarkdown } from "./lua_editor/markdown_editor";

// Marks a transaction that brings the textarea's value in, so the update
// listener does not send it back to the server.
const remote = Annotation.define();

const light = HighlightStyle.define([
  { tag: tags.propertyName, color: "#1d4ed8" },
  { tag: tags.atom, color: "#7c3aed" },
  { tag: tags.keyword, color: "#7c3aed" },
  { tag: tags.comment, color: "#6b7280", fontStyle: "italic" },
  { tag: tags.string, color: "#047857" },
  { tag: tags.number, color: "#b45309" },
  { tag: tags.standard(tags.variableName), color: "#1d4ed8" },
]);

const dark = HighlightStyle.define([
  { tag: tags.propertyName, color: "#93c5fd" },
  { tag: tags.atom, color: "#c4b5fd" },
  { tag: tags.keyword, color: "#c4b5fd" },
  { tag: tags.comment, color: "#9ca3af", fontStyle: "italic" },
  { tag: tags.string, color: "#6ee7b7" },
  { tag: tags.number, color: "#fcd34d" },
  { tag: tags.standard(tags.variableName), color: "#93c5fd" },
]);

// The app's input look (border, rounded, gray-700 in dark), xs monospace,
// at least ~12 rows and at most ~30 before it scrolls.
const base = EditorView.theme({
  "&": {
    fontSize: "0.75rem",
    border: "1px solid var(--lua-editor-border)",
    borderRadius: "0.25rem",
    backgroundColor: "var(--lua-editor-bg)",
    color: "var(--lua-editor-fg)",
  },
  "&.cm-focused": { outline: "2px solid #3b82f6", outlineOffset: "0" },
  ".cm-scroller": {
    fontFamily:
      'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
    lineHeight: "1.25rem",
    minHeight: "15.5rem",
    maxHeight: "38rem",
    overflow: "auto",
  },
  ".cm-content": { caretColor: "var(--lua-editor-fg)" },
  ".cm-gutters": {
    backgroundColor: "var(--lua-editor-gutter-bg)",
    color: "var(--lua-editor-gutter-fg)",
    borderRight: "1px solid var(--lua-editor-border)",
  },
  ".cm-tooltip.cm-tooltip-hover": {
    backgroundColor: "var(--lua-editor-gutter-bg)",
    color: "var(--lua-editor-fg)",
    border: "1px solid var(--lua-editor-border)",
    borderRadius: "0.25rem",
  },
  // The completion list is as wide as the text, less room for its rows'
  // descriptions on a wide editor (tooltipExtension); a row too long for it
  // ends in an ellipsis and shows its whole text on hover
  // (completionRowTitles).
  ".cm-tooltip.cm-tooltip-autocomplete": { width: "var(--alternera-completion-width, auto)" },
  ".cm-tooltip.cm-tooltip-autocomplete > ul": { maxWidth: "none", minWidth: "0" },
  ".cm-lua-hover": { maxWidth: "28rem", padding: "0.25rem 0.5rem", lineHeight: "1.1rem" },
  ".cm-lua-hover-head": {
    fontFamily:
      'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
    fontWeight: "600",
    marginBottom: "0.125rem",
  },
  ".cm-lua-hover-detail": { fontWeight: "400", color: "var(--lua-editor-gutter-fg)" },
});

const lightChrome = EditorView.theme(
  {
    "&": {
      "--lua-editor-bg": "#ffffff",
      "--lua-editor-fg": "#111827",
      "--lua-editor-border": "#d1d5db",
      "--lua-editor-gutter-bg": "#f9fafb",
      "--lua-editor-gutter-fg": "#6b7280",
    },
    // Translucent: the selection is drawn BEHIND the text
    // (.cm-selectionLayer), so an opaque current-line background would hide
    // a selection on that line.
    ".cm-activeLine": { backgroundColor: "rgba(229, 231, 235, 0.45)" },
    ".cm-activeLineGutter": { backgroundColor: "#e5e7eb" },
    ".cm-selectionBackground": { backgroundColor: "#dbeafe" },
    "&.cm-focused > .cm-scroller > .cm-selectionLayer .cm-selectionBackground": {
      backgroundColor: "#bfdbfe",
    },
  },
  { dark: false },
);

const darkChrome = EditorView.theme(
  {
    "&": {
      "--lua-editor-bg": "#374151",
      "--lua-editor-fg": "#ffffff",
      "--lua-editor-border": "#4b5563",
      "--lua-editor-gutter-bg": "#1f2937",
      "--lua-editor-gutter-fg": "#9ca3af",
    },
    ".cm-activeLine": { backgroundColor: "rgba(75, 85, 99, 0.35)" },
    ".cm-activeLineGutter": { backgroundColor: "#4b5563" },
    ".cm-selectionBackground": { backgroundColor: "rgba(30, 64, 175, 0.45)" },
    "&.cm-focused > .cm-scroller > .cm-selectionLayer .cm-selectionBackground": {
      backgroundColor: "rgba(37, 99, 235, 0.6)",
    },
  },
  { dark: true },
);

// A JSON body template: the placeholders a template resolves, `${…}` and
// the tenant variables `{{…}}`, marked as tokens of their own wherever
// they stand (in a string or as a bare value), over the JSON colouring.
const PLACEHOLDER = /\$\{[^}\n]*\}|\{\{[^}\n]*\}\}/g;

const placeholderMark = Decoration.mark({ class: "cm-template-placeholder" });

const placeholders = ViewPlugin.fromClass(
  class {
    constructor(view) {
      this.decorator = new MatchDecorator({ regexp: PLACEHOLDER, decoration: placeholderMark });
      this.decorations = this.decorator.createDeco(view);
    }

    update(update) {
      this.decorations = this.decorator.updateDeco(update, this.decorations);
    }
  },
  { decorations: (plugin) => plugin.decorations },
);

const placeholderTheme = EditorView.baseTheme({
  ".cm-template-placeholder": { fontWeight: "600", borderRadius: "0.125rem" },
  "&light .cm-template-placeholder": { color: "#be185d", backgroundColor: "#fce7f3" },
  "&dark .cm-template-placeholder": { color: "#f9a8d4", backgroundColor: "rgba(131, 24, 67, 0.45)" },
});

// Sticky: matched at an index (`placeholderAt/2`), the text never sliced.
const PLACEHOLDER_AT = /\$\{[^}\n]*\}|\{\{[^}\n]*\}\}/y;

// The placeholder that starts at `i`, or null.
function placeholderAt(text, i) {
  PLACEHOLDER_AT.lastIndex = i;
  const match = PLACEHOLDER_AT.exec(text);
  return match ? match[0] : null;
}

// The template pretty-printed (two spaces), or null when it is not JSON
// once its placeholders are set aside. Only the whitespace between tokens
// changes: keys keep their order, a duplicate key stays, and a number is
// written as it was typed (`1.0`, `12345678901234567890`), since the text
// is re-indented token by token and never turned into JS values. A
// placeholder (`${…}`, `{{…}}`) is one token, in a string or as a value.
export function formatJsonTemplate(text) {
  if (!jsonTemplate(text)) return null;

  let out = "";
  let depth = 0;
  const newline = () => "\n" + "  ".repeat(depth);

  for (let i = 0; i < text.length; ) {
    const char = text[i];

    if (char === '"') {
      const end = stringEnd(text, i);
      out += text.slice(i, end);
      i = end;
      continue;
    }

    const placeholder = placeholderAt(text, i);
    if (placeholder) {
      out += placeholder;
      i += placeholder.length;
      continue;
    }

    if (/\s/.test(char)) {
      i += 1;
      continue;
    }

    if (char === "{" || char === "[") {
      const close = char === "{" ? "}" : "]";
      const next = nextToken(text, i + 1);
      if (text[next] === close) {
        out += char + close;
        i = next + 1;
      } else {
        depth += 1;
        out += char + newline();
        i += 1;
      }
    } else if (char === "}" || char === "]") {
      depth -= 1;
      out += newline() + char;
      i += 1;
    } else if (char === ",") {
      out += "," + newline();
      i += 1;
    } else if (char === ":") {
      out += ": ";
      i += 1;
    } else {
      out += char;
      i += 1;
    }
  }

  return out;
}

// Whether the text is JSON once each placeholder stands for a string, as
// it does when the template resolves.
function jsonTemplate(text) {
  let probe = "";

  for (let i = 0; i < text.length; ) {
    if (text[i] === '"') {
      const end = stringEnd(text, i);
      probe += text.slice(i, end).replace(/\$\{[^}\n]*\}|\{\{[^}\n]*\}\}/g, "x");
      i = end;
      continue;
    }

    const placeholder = placeholderAt(text, i);
    if (placeholder) {
      probe += '"x"';
      i += placeholder.length;
      continue;
    }

    probe += text[i];
    i += 1;
  }

  try {
    JSON.parse(probe);
    return true;
  } catch (_err) {
    return false;
  }
}

// The index just past the string that opens at `start` (its closing quote
// included), escapes skipped; the text's end for one never closed.
function stringEnd(text, start) {
  for (let i = start + 1; i < text.length; i += 1) {
    if (text[i] === "\\") i += 1;
    else if (text[i] === '"') return i + 1;
  }
  return text.length;
}

// The index of the next character that is not whitespace, from `from`.
function nextToken(text, from) {
  let i = from;
  while (i < text.length && /\s/.test(text[i])) i += 1;
  return i;
}

function themeExtension(isDark) {
  return isDark ? [darkChrome, syntaxHighlighting(dark)] : [lightChrome, syntaxHighlighting(light)];
}

// The StreamLanguage tree names a token's node after its style, so a
// "string" or "comment" node at the cursor: no completions in a comment,
// and only option values (luaCompletions' `inString`) in a string.
function tokenKind(state, pos) {
  const node = syntaxTree(state).resolveInner(pos, -1);
  return /comment/.test(node.name) ? "comment" : /string/.test(node.name) ? "string" : null;
}

// `scriptContext` is luaCompletions' context: "step" or "mock".
function completionSource(getFieldTree, scriptContext) {
  const snippets = SNIPPETS.map(({ label, detail, template }) =>
    snippetCompletion(template, { label, detail, type: "text" }),
  );

  return (context) => {
    const kind = tokenKind(context.state, context.pos);
    if (kind === "comment") return null;

    const line = context.state.doc.lineAt(context.pos);
    const textBefore = line.text.slice(0, context.pos - line.from);
    const result = luaCompletions(
      textBefore,
      getFieldTree(),
      kind === "string",
      scriptContext,
      context.state.sliceDoc(0, context.pos),
    );
    if (!result) return null;
    if (
      result.from === textBefore.length &&
      !context.explicit &&
      !result.eager &&
      !/\.$/.test(textBefore)
    ) {
      return null;
    }

    return {
      from: line.from + result.from,
      options: result.snippets ? [...result.options, ...snippets] : result.options,
      validFor: result.validFor || /^\w*$/,
    };
  };
}

// The doc of the helper, member, hook or option key under the pointer
// (luaHover), as completion shows it: the signature, then the text.
const hoverDocs = (scriptContext) =>
  hoverTooltip((view, pos, side) => luaTooltip(view, pos, side, scriptContext));

// The Lua doc under the pointer as a tooltip, or null.
function luaTooltip(view, pos, side, scriptContext) {
  if (tokenKind(view.state, side < 0 ? pos : pos + 1)) return null;
  const line = view.state.doc.lineAt(pos);
  const doc = luaHover(line.text, pos - line.from, side, scriptContext);
  if (!doc || !doc.info) return null;
  return docTooltip(line.from, doc);
}

// A tooltip over `doc.from`..`doc.to` of the line at `lineFrom`: the
// label (a function's with its signature), the detail, then the text.
function docTooltip(lineFrom, doc) {
  return {
    pos: lineFrom + doc.from,
    end: lineFrom + doc.to,
    above: true,
    create() {
      const dom = document.createElement("div");
      dom.className = "cm-lua-hover";
      const head = dom.appendChild(document.createElement("div"));
      head.className = "cm-lua-hover-head";
      head.textContent =
        doc.type !== "function"
          ? doc.label
          : doc.detail.startsWith("(")
            ? doc.label + doc.detail
            : `${doc.label} ${doc.detail}`;
      if (doc.type !== "function" && doc.detail) {
        const detail = head.appendChild(document.createElement("span"));
        detail.className = "cm-lua-hover-detail";
        detail.textContent = " " + doc.detail;
      }
      dom.appendChild(document.createElement("div")).textContent = doc.info;
      return { dom };
    },
  };
}

// The Text layouts' completions (pipeline_completions.js,
// test_completions.js, on yaml_text.js): the keys a mapping takes and the
// values a field does, from the server's schema; the Lua editor's own
// inside the text's Lua block. A key list opens by itself once a letter is
// typed, after a new list item's dash (with whole entries as snippets), a
// value list after `key: `, or on Ctrl-Space. A result's `needs` are
// what the schema lacks for a fuller list (a database's tables, say): each
// goes to `onNeed`, and the list opens again when an answer arrives while
// the cursor is where it asked (`completeAgain`).
function textCompletionSource(complete, getSchema, luaSource, onNeed) {
  return (context) => {
    const line = context.state.doc.lineAt(context.pos);
    const textBefore = line.text.slice(0, context.pos - line.from);
    const lines = context.state.doc.toJSON();
    const result = complete(lines, line.number - 1, textBefore, getSchema());
    if (!result) return null;
    if (result.needs && onNeed) result.needs.forEach(onNeed);
    if (result.lua) return luaSource(context);
    if (result.from === textBefore.length && !context.explicit && !/:\s$/.test(textBefore) && !result.fresh) {
      return null;
    }

    const options = result.options.map(({ snippet, ...option }) =>
      snippet ? snippetCompletion(snippet, option) : option,
    );
    return { from: line.from + result.from, options, validFor: /^[\w-]*$/ };
  };
}

// The Text layouts' hover: a key's or a value's doc, the Lua docs (of
// `scriptContext`) inside the text's Lua block.
const textHoverDocs = (hover, getSchema, scriptContext) =>
  hoverTooltip((view, pos, side) => {
    const line = view.state.doc.lineAt(pos);
    const doc = hover(view.state.doc.toJSON(), line.number - 1, pos - line.from, getSchema());
    if (!doc) return null;
    if (doc.lua) return luaTooltip(view, pos, side, scriptContext);
    return doc.info ? docTooltip(line.from, doc) : null;
  });

// The Text layouts: a document's colouring, completion, hover and the
// script context of its Lua block. `script` and `height` are optional:
// "camel_yaml" (a Camel step's routes written here, PluginHosts.StepEditor,
// camel_completions.js) holds no Lua, in a shorter box (`height`) that
// fits a step card.
const TEXT_LANGUAGES = {
  pipeline_yaml: { mode: pipelineYaml, complete: pipelineCompletions, hover: pipelineHover, script: "step" },
  test_yaml: { mode: testYaml, complete: testCompletions, hover: testHover, script: "mock" },
  camel_yaml: {
    mode: yaml,
    complete: camelCompletions,
    hover: camelHover,
    height: { minHeight: "12rem", maxHeight: "28rem" },
  },
};

// The Text layout's suggestion (Assistant.Completion): the text the
// assistant would insert, drawn dimmed at the cursor until Tab takes it
// or Esc, an edit or a cursor move drops it.
const setGhostEffect = StateEffect.define();

class GhostWidget extends WidgetType {
  constructor(text) {
    super();
    this.text = text;
  }

  eq(other) {
    return other.text === this.text;
  }

  toDOM() {
    const ghost = document.createElement("span");
    ghost.className = "cm-ghost-text";
    ghost.textContent = this.text;
    return ghost;
  }

  ignoreEvent() {
    return true;
  }
}

const ghostText = StateField.define({
  create: () => null,
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setGhostEffect)) return effect.value;
    }
    return value && (tr.docChanged || tr.selection) ? null : value;
  },
  provide: (field) =>
    EditorView.decorations.from(field, (ghost) =>
      ghost
        ? Decoration.set([Decoration.widget({ widget: new GhostWidget(ghost.text), side: 1 }).range(ghost.pos)])
        : Decoration.none,
    ),
});

const ghostTheme = EditorView.baseTheme({
  ".cm-ghost-text": { whiteSpace: "pre", opacity: "0.55", fontStyle: "italic" },
});

// Tab takes the suggestion, Esc drops it, Alt-\ asks for one; ahead of
// completion's Tab and indenting.
function ghostKeymap(onSuggest) {
  return Prec.highest(
    keymap.of([
      {
        key: "Tab",
        run(view) {
          const ghost = view.state.field(ghostText, false);
          if (!ghost) return false;
          view.dispatch({
            changes: { from: ghost.pos, insert: ghost.text },
            selection: { anchor: ghost.pos + ghost.text.length },
            effects: setGhostEffect.of(null),
            userEvent: "input.complete",
          });
          return true;
        },
      },
      {
        key: "Escape",
        run(view) {
          if (!view.state.field(ghostText, false)) return false;
          view.dispatch({ effects: setGhostEffect.of(null) });
          return true;
        },
      },
      {
        key: "Alt-\\",
        run() {
          if (!onSuggest) return false;
          onSuggest();
          return true;
        },
      },
    ]),
  );
}

// The Text layout's diagnostics written out at the end of their line,
// dimmed, so the reason is read without pointing at the marker; the whole
// message is the note's title. A widget inside the line, so a note coming
// or going never moves the lines below.
const setNotesEffect = StateEffect.define();

class NoteWidget extends WidgetType {
  constructor(severity, message) {
    super();
    this.severity = severity;
    this.message = message;
  }

  eq(other) {
    return other.severity === this.severity && other.message === this.message;
  }

  toDOM() {
    const note = document.createElement("span");
    note.className = `cm-diagnostic-note cm-diagnostic-note-${this.severity}`;
    note.textContent = this.message;
    note.title = this.message;
    return note;
  }

  ignoreEvent() {
    return false;
  }
}

const diagnosticNotes = StateField.define({
  create: () => Decoration.none,
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setNotesEffect)) return effect.value;
    }
    return tr.docChanged ? value.map(tr.changes) : value;
  },
  provide: (field) => EditorView.decorations.from(field),
});

const diagnosticNoteTheme = EditorView.baseTheme({
  ".cm-diagnostic-note": {
    marginLeft: "2em",
    fontStyle: "italic",
    whiteSpace: "pre",
    overflow: "hidden",
    textOverflow: "ellipsis",
    display: "inline-block",
    maxWidth: "40em",
    verticalAlign: "bottom",
  },
  "&light .cm-diagnostic-note-error": { color: "#b91c1c" },
  "&dark .cm-diagnostic-note-error": { color: "#fca5a5" },
  "&light .cm-diagnostic-note-warning": { color: "#a16207" },
  "&dark .cm-diagnostic-note-warning": { color: "#fde68a" },
});

// One note per line: its messages joined, the most severe one's colour.
function noteDecorations(marks, doc) {
  const byLine = new Map();
  for (const mark of marks) {
    const line = doc.lineAt(mark.from);
    const entry = byLine.get(line.number) || { to: line.to, severity: "warning", messages: [] };
    if (mark.severity === "error") entry.severity = "error";
    entry.messages.push(mark.message);
    byLine.set(line.number, entry);
  }
  const ranges = [...byLine.values()]
    .sort((a, b) => a.to - b.to)
    .map((e) =>
      Decoration.widget({ widget: new NoteWidget(e.severity, e.messages.join(" · ")), side: 1 }).range(e.to),
    );
  return Decoration.set(ranges);
}

// The others' carets in this source (editing together): a bar in the
// participant's colour (a background class) with its name above, at its
// offset; below on the first line, where the scroller would clip it. Replaced as a whole by `setRemoteCarets`; mapped through the
// document's changes in between, so a caret stays at its text while this
// participant types before it.
const setRemoteCaretsEffect = StateEffect.define();

class RemoteCaretWidget extends WidgetType {
  constructor(name, color, below) {
    super();
    this.name = name;
    this.color = color;
    this.below = below;
  }

  eq(other) {
    return other.name === this.name && other.color === this.color && other.below === this.below;
  }

  toDOM() {
    const wrap = document.createElement("span");
    wrap.className = "cm-remote-caret";
    wrap.setAttribute("aria-hidden", "true");
    const bar = wrap.appendChild(document.createElement("span"));
    bar.className = `cm-remote-caret-bar ${this.color || "bg-gray-500"}`;
    const flag = wrap.appendChild(document.createElement("span"));
    flag.className = `cm-remote-caret-flag ${this.below ? "cm-remote-caret-flag-below " : ""}${this.color || "bg-gray-500"} text-white`;
    flag.textContent = this.name || "";
    return wrap;
  }

  ignoreEvent() {
    return true;
  }
}

function remoteCaretDecorations(carets, doc) {
  const ranges = carets
    .filter((c) => Number.isInteger(c.offset) && c.offset >= 0)
    .map((c) => ({ at: Math.min(c.offset, doc.length), c }))
    .sort((a, b) => a.at - b.at)
    .map(({ at, c }) =>
      Decoration.widget({
        widget: new RemoteCaretWidget(c.name, c.color, doc.lineAt(at).number === 1),
        side: 1,
      }).range(at),
    );
  return Decoration.set(ranges);
}

const remoteCarets = StateField.define({
  create: () => Decoration.none,
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setRemoteCaretsEffect)) return remoteCaretDecorations(effect.value, tr.state.doc);
    }
    return tr.docChanged ? value.map(tr.changes) : value;
  },
  provide: (field) => EditorView.decorations.from(field),
});

// The Text layouts' marks (AlterneraWeb.EditingTextMarks): where the
// others are and what an agent changed, a tinted line in the participant's colour
// (`css`) and a flag at its end, mapped through the document's changes as the
// carets are. A "changed" flag is a button: a click is its Seen (`onSeen`).
const setTextMarksEffect = StateEffect.define();

class TextMarkWidget extends WidgetType {
  constructor(mark, onSeen) {
    super();
    this.mark = mark;
    this.onSeen = onSeen;
  }

  eq(other) {
    return JSON.stringify(other.mark) === JSON.stringify(this.mark);
  }

  toDOM() {
    const { kind, name, color, recent, keys, title } = this.mark;
    const seen = kind === "changed";
    const flag = document.createElement(seen ? "button" : "span");
    flag.className = `cm-editing-flag ${color || "bg-gray-500"} text-white${recent ? " editing-mark-pulse" : ""}`;
    flag.textContent = seen ? `${name} changed` : name;
    flag.title = title || "";
    flag.dataset.editingTextMark = kind;
    if (seen) {
      flag.type = "button";
      flag.addEventListener("mousedown", (event) => {
        event.preventDefault();
        if (this.onSeen) this.onSeen(keys || []);
      });
    }
    return flag;
  }

  ignoreEvent() {
    return true;
  }
}

function textMarkDecorations(marks, doc, onSeen) {
  const ranges = [];
  const tinted = new Set();
  for (const mark of marks) {
    if (!Number.isInteger(mark.line) || mark.line < 1 || mark.line > doc.lines) continue;
    const line = doc.line(mark.line);
    if (!tinted.has(mark.line)) {
      tinted.add(mark.line);
      ranges.push(
        Decoration.line({
          class: "cm-editing-line",
          attributes: { style: `--editing-line-color: ${mark.css || "rgb(99 102 241)"}` },
        }).range(line.from),
      );
    }
    ranges.push(Decoration.widget({ widget: new TextMarkWidget(mark, onSeen), side: 2 }).range(line.to));
  }
  return Decoration.set(ranges, true);
}

const textMarks = StateField.define({
  create: () => Decoration.none,
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setTextMarksEffect)) return effect.value;
    }
    return tr.docChanged ? value.map(tr.changes) : value;
  },
  provide: (field) => EditorView.decorations.from(field),
});

const textMarkTheme = EditorView.baseTheme({
  ".cm-editing-line": {
    backgroundColor: "color-mix(in srgb, var(--editing-line-color) 12%, transparent)",
    boxShadow: "inset 3px 0 0 var(--editing-line-color)",
  },
  ".cm-editing-flag": {
    marginLeft: "0.75em",
    padding: "0 6px",
    borderRadius: "9999px",
    fontFamily: "ui-sans-serif, system-ui, sans-serif",
    fontSize: "10px",
    lineHeight: "14px",
    fontWeight: "600",
    whiteSpace: "nowrap",
    verticalAlign: "middle",
  },
  "button.cm-editing-flag": { cursor: "pointer", border: "0" },
});

// The caret is an inline box of no size: its bar and flag are positioned
// out of the line, so a caret arriving or leaving never changes a line's
// height (an inline-block as tall as the line pushed the lines under it
// down by a pixel or two whenever another participant's caret came in).
const remoteCaretTheme = EditorView.baseTheme({
  ".cm-remote-caret": { position: "relative", display: "inline", width: "0" },
  ".cm-remote-caret-bar": { position: "absolute", left: "-1px", top: "-0.1em", width: "2px", height: "1.2em" },
  ".cm-remote-caret-flag": {
    position: "absolute",
    left: "-1px",
    bottom: "100%",
    whiteSpace: "nowrap",
    fontSize: "10px",
    lineHeight: "14px",
    fontWeight: "600",
    padding: "0 4px",
    borderRadius: "3px 3px 3px 0",
    fontFamily: "ui-sans-serif, system-ui, sans-serif",
    zIndex: "10",
    pointerEvents: "none",
  },
  ".cm-remote-caret-flag-below": { bottom: "auto", top: "100%", borderRadius: "0 3px 3px 3px" },
});

// What a language brings: Lua's colouring, completion and hover docs; or,
// for a JSON body template, JSON's colouring with the placeholders marked
// and the `${…}` references completed (`getFields()`, the entries
// `TemplateSuggestions` lists, lua_editor/template_completions.js), in a
// shorter box (a body is usually a few lines). "lua_mock" is Lua for a
// mock's response script: the completions and docs of its context.
function languageExtensions(
  language,
  getFieldTree,
  getSchema,
  onSuggest,
  getFields,
  fill,
  onNeed,
  getServerMarks,
) {
  // A pipeline or a test as YAML, its Lua block coloured as Lua, in a box
  // as tall as the page leaves; completion and hover from the schema.
  const text = TEXT_LANGUAGES[language];
  if (text) {
    return [
      StreamLanguage.define(text.mode),
      diagnosticNotes,
      diagnosticNoteTheme,
      ghostText,
      ghostTheme,
      ghostKeymap(onSuggest),
      ...(text.complete
        ? [
            autocompletion({
              positionInfo: completionInfoPosition,
              override: [
                textCompletionSource(text.complete, getSchema, completionSource(getFieldTree, text.script), onNeed),
              ],
            }),
          ]
        : []),
      ...(text.hover ? [textHoverDocs(text.hover, getSchema, text.script)] : []),
      EditorView.theme({
        ".cm-scroller": text.height || { minHeight: "24rem", maxHeight: "calc(100dvh - 17rem)" },
      }),
    ];
  }

  // A stored JSON Schema (the Schemas tab): JSON's colouring, keywords
  // and values completed, keyword docs on hover, and its problems marked
  // as it is typed (lua_editor/json_schema_core.js). `getFields()` is the
  // tenant's stored schema names, for "registry:" references.
  // With `fill` the scroller drops the base theme's 38rem cap: the editor
  // fills its container, and a capped scroller would end above the
  // editor's bottom, leaving an empty band with the text cut off.
  const fillTheme = EditorView.theme({
    "&": { height: "100%" },
    ".cm-scroller": { maxHeight: "none" },
  });

  // With `fill` (the Workbench tab) the editor takes its container's
  // height, which the tab's layout stretches to the space it has (its
  // container keeps a minimum, so a short window scrolls the tab rather
  // than the editor spilling over what follows); in the modal it is a box
  // of its own.
  if (language === "json_schema") {
    return [
      StreamLanguage.define(json),
      ...jsonSchemaExtensions(getFields, docTooltip),
      fill
        ? fillTheme
        : EditorView.theme({ ".cm-scroller": { minHeight: "16rem", maxHeight: "28rem" } }),
    ];
  }

  // A stored JSON Schema as YAML (its text, kept as written): YAML's
  // colouring, with what "json_schema" knows reached through the text's
  // indentation (lua_editor/json_schema_yaml_core.js), and the server's
  // marks for YAML that does not read drawn with the linter's.
  if (language === "json_schema_yaml") {
    return [
      StreamLanguage.define(yaml),
      ...jsonSchemaYamlExtensions(getFields, docTooltip, getServerMarks),
      fill
        ? fillTheme
        : EditorView.theme({ ".cm-scroller": { minHeight: "16rem", maxHeight: "28rem" } }),
    ];
  }

  // A plain YAML document (an API definition's OpenAPI document in the
  // Workbench): YAML's colouring; the server marks what does not read
  // (setDiagnosticsList); OpenAPI 3.1's objects completed and their fields
  // explained on hover (lua_editor/openapi_core.js), the JSON Schema
  // editor's inside a schema; its x-alternera-dependencies from the
  // tenant's released namespaces (lua_editor/openapi_completions.js).
  // `getFields()` is {dependencies, schemas} (the stored schema names, for
  // registry: references), or the dependencies alone. With `fill` it takes
  // its container's height.
  if (language === "yaml") {
    const fieldsOf = () => getFields() || [];
    const dependencies = () => (Array.isArray(fieldsOf()) ? fieldsOf() : fieldsOf().dependencies || []);
    const schemaNames = () => (Array.isArray(fieldsOf()) ? [] : fieldsOf().schemas || []);
    return [
      StreamLanguage.define(yaml),
      autocompletion({
        positionInfo: completionInfoPosition,
        override: [openapiCompletionSource(dependencies, startCompletion), openapiSource(schemaNames)],
      }),
      hoverTooltip((view, pos) => {
        const doc = openapiHoverAt(view.state.doc.toString(), pos);
        if (!doc) return null;
        const line = view.state.doc.lineAt(doc.from);
        return docTooltip(line.from, { ...doc, from: doc.from - line.from, to: doc.to - line.from, type: "keyword" });
      }),
      fill
        ? fillTheme
        : EditorView.theme({ ".cm-scroller": { minHeight: "16rem", maxHeight: "28rem" } }),
    ];
  }

  if (language === "json_template") {
    return [
      StreamLanguage.define(json),
      placeholders,
      placeholderTheme,
      autocompletion({ positionInfo: completionInfoPosition, override: [templateCompletionSource(getFields)] }),
      EditorView.theme({ ".cm-scroller": { minHeight: "6.5rem" } }),
    ];
  }

  // A language a plugin registered (lua_editor/registered_modes.js), such
  // as a language step's source on the WebAssembly framework: its colouring
  // only. Script's completions and docs name `req`, `res` and its helper
  // tables, which those steps do not have.
  const registered = registeredMode(language);
  if (registered) return [StreamLanguage.define(registered.parser)];

  // A language neither this editor nor a plugin knows: plain text, never
  // Script's Lua.
  if (language && language !== "lua" && language !== "lua_mock") return [];

  const scriptContext = language === "lua_mock" ? "mock" : "step";

  return [
    StreamLanguage.define(lua),
    autocompletion({ positionInfo: completionInfoPosition, override: [completionSource(getFieldTree, scriptContext)] }),
    hoverDocs(scriptContext),
  ];
}

// Opens an editor in `parent` holding `doc`. `onChange(doc)` hears every
// change the user makes (not the ones `setDoc` brings in); `onCaret(offset)`
// hears the caret's place while the editor has the focus, and null when it
// loses it. `onLines({from, to})` hears the lines the selection covers
// (1-based, `from` <= `to`; one line for a bare caret) while the editor has
// the focus, only when they change, and is not told when the focus goes:
// the assistant's place (assets/js/assistant_place.js) keeps the last
// lines. `language` is "lua" (the default), "lua_mock", "json_template",
// "json_schema", "json_schema_yaml", "yaml", "pipeline_yaml", "test_yaml"
// or "camel_yaml". `pasteJson(text)`, when given, turns pasted JSON into
// YAML: a promise of {yaml} or {error} (the server's answer; on anything
// but {yaml} the text is pasted as it is). With a find box beside the
// editor (lua_editor/find.js), `onFound({total, index})` hears its matches
// change, and `onFindKey(selected)` takes Ctrl/Cmd+F, with the selected
// text (one line of it at most), to go to the box.
function create({
  parent,
  doc,
  readOnly,
  fields,
  isDark,
  onChange,
  onCaret,
  onLines,
  labelledBy,
  label,
  language,
  schema,
  onSuggest,
  onNeed,
  formatWorkerSrc,
  fill,
  pasteJson,
  formatYaml,
  onFound,
  onFindKey,
}) {
  const readOnlyConf = new Compartment();
  const themeConf = new Compartment();
  const tooltipConf = new Compartment();
  // `fields` are the step input's JSON paths for Lua, the `${…}`
  // references for a JSON body template.
  let rawFields = fields || [];
  let fieldTree = buildFieldTree(Array.isArray(fields) ? fields : []);
  let pipelineSchema = schema || {};
  let lastLines = null;
  // The server's marks for a language that lints itself
  // ("json_schema_yaml"): [{line, severity, message}], drawn by its linter.
  let serverDiagnostics = [];
  const serverMarks = (doc) =>
    serverDiagnostics
      .filter((d) => Number.isInteger(d.line) && d.line >= 1 && d.line <= doc.lines && d.message)
      .map((d) => {
        const { from, to } = doc.line(d.line);
        return { from, to, severity: d.severity === "warning" ? "warning" : "error", message: d.message };
      });

  const view = new EditorView({
    parent,
    state: EditorState.create({
      doc,
      extensions: [
        lineNumbers(),
        lintGutter(),
        highlightActiveLineGutter(),
        highlightSpecialChars(),
        history(),
        drawSelection(),
        indentOnInput(),
        bracketMatching(),
        closeBrackets(),
        highlightActiveLine(),
        EditorState.tabSize.of(2),
        ...languageExtensions(
          language,
          () => fieldTree,
          () => pipelineSchema,
          onSuggest,
          () => rawFields,
          fill,
          onNeed,
          serverMarks,
        ),
        pasteJson ? pasteJsonHandler(pasteJson) : [],
        onFound ? findExtension(onFound) : [],
        onFindKey
          ? keymap.of([
              {
                key: "Mod-f",
                run: (v) => {
                  const { from, to } = v.state.selection.main;
                  onFindKey(v.state.sliceDoc(from, to).split("\n")[0]);
                  return true;
                },
              },
            ])
          : [],
        keymap.of([
          ...closeBracketsKeymap,
          ...defaultKeymap,
          ...historyKeymap,
          ...completionKeymap,
          // Tab accepts the highlighted completion, as Enter does; with no
          // list open acceptCompletion does nothing and Tab indents.
          { key: "Tab", run: acceptCompletion },
          indentWithTab,
        ]),
        base,
        themeConf.of(themeExtension(isDark)),
        tooltipConf.of(tooltipExtension()),
        readOnlyConf.of(readOnlyExtension(readOnly)),
        // The editable area's name: a visible label's id, or, with none on the
        // page, the name its stand-in textarea had. An explicit tab stop keeps
        // the text reachable, and its scroller scrollable, from the keyboard
        // when it is read-only and so not editable.
        EditorView.contentAttributes.of({
          tabindex: "0",
          ...(labelledBy ? { "aria-labelledby": labelledBy } : label ? { "aria-label": label } : {}),
        }),

        remoteCarets,
        remoteCaretTheme,
        textMarks,
        textMarkTheme,

        EditorView.updateListener.of((update) => {
          if (!onLines || !update.view.hasFocus) return;
          if (!(update.selectionSet || update.focusChanged || update.docChanged)) return;
          const { from, to } = update.state.selection.main;
          const doc = update.state.doc;
          const lines = { from: doc.lineAt(from).number, to: doc.lineAt(to).number };
          if (lastLines && lastLines.from === lines.from && lastLines.to === lines.to) return;
          lastLines = lines;
          onLines(lines);
        }),

        EditorView.updateListener.of((update) => {
          if (!onCaret) return;
          if (update.focusChanged && !update.view.hasFocus) onCaret(null);
          else if (update.view.hasFocus && (update.selectionSet || update.focusChanged || update.docChanged))
            onCaret(update.state.selection.main.head);
        }),

        EditorView.updateListener.of((update) => {
          if (!update.docChanged) return;
          if (update.transactions.some((tr) => tr.annotation(remote))) return;
          onChange(update.state.doc.toString());
        }),
      ],
    }),
  });

  // Escape belongs to the editor: it closes the completion popup, and
  // Escape then Tab moves focus on. The pipeline editor's dialog closes on
  // an Escape that reaches the window (phx-window-keydown), which would
  // throw away unsaved edits, so it goes no further than the editor's
  // container. CodeMirror has handled it by then (its completion keymap
  // takes the key without stopping it), so this runs whatever handled it.
  const stopEscape = (event) => {
    if (event.key === "Escape") event.stopPropagation();
  };

  parent.addEventListener("keydown", stopEscape);

  // A fullscreen element shows nothing outside it, so the tooltips move
  // into it while one is shown and back to <body> after.
  const onFullscreen = () => view.dispatch({ effects: tooltipConf.reconfigure(tooltipExtension()) });
  document.addEventListener("fullscreenchange", onFullscreen);

  return {
    view,
    getDoc: () => view.state.doc.toString(),
    hasFocus: () => view.hasFocus,
    // Replaces the document with `text` unless it already is that. Only
    // the part that differs is changed (what both start and end with
    // stays), so the cursor and the scroll position move with the text
    // around them instead of going back to the top.
    setDoc(text) {
      const current = view.state.doc.toString();
      if (current === text) return;
      let from = 0;
      const max = Math.min(current.length, text.length);
      while (from < max && current.charCodeAt(from) === text.charCodeAt(from)) from += 1;
      let end = 0;
      while (
        end < max - from &&
        current.charCodeAt(current.length - 1 - end) === text.charCodeAt(text.length - 1 - end)
      ) {
        end += 1;
      }
      view.dispatch({
        changes: { from, to: current.length - end, insert: text.slice(from, text.length - end) },
        annotations: remote.of(true),
      });
    },
    setReadOnly(flag) {
      view.dispatch({ effects: readOnlyConf.reconfigure(readOnlyExtension(flag)) });
    },
    // The source formatted in place, as an edit of the user's (it reaches
    // the textarea and the server, and undo takes it back): a JSON body
    // template pretty-printed here, Lua by StyLua in a worker, YAML by the
    // server (`formatYaml`, Alternera.YamlFormat, which keeps its
    // comments); the result of those two is a promise. The outcome: "done"
    // (a blank source included, which has nothing to format), "invalid"
    // (it does not parse: a template once its placeholders are set aside),
    // "changed" (YAML laid out so that formatting would change its data),
    // "too_large" (YAML past the server's limit),
    // "failed" (the formatter could not run) or "skipped" (read only, YAML
    // with no `formatYaml`, or the text changed while the worker or the
    // server worked); nothing changes unless "done".
    format() {
      if (view.state.readOnly) return "skipped";
      const current = view.state.doc.toString();
      if (current.trim() === "") return "done";
      const registered = registeredMode(language);
      // A registered language is formatted only by the worker its step
      // editor names; without one there is nothing to format it with.
      if (registered && !formatWorkerSrc) return "skipped";
      // Nor is a language neither this editor nor a plugin knows.
      if (!registered && language && !OWN_LANGUAGES.has(language) && !TEXT_LANGUAGES[language]) return "skipped";
      const syntax = WORKER_FORMATTED[language || "lua"] || (registered && (registered.formatSyntax || "default"));
      if (syntax) {
        if (!formatWorkerSrc) return "failed";
        return formatInWorker(formatWorkerSrc, current, syntax).then(({ source, error }) => {
          if (error !== undefined) return error;
          if (view.state.readOnly || view.state.doc.toString() !== current) return "skipped";
          if (source !== current) {
            view.dispatch({ changes: { from: 0, to: current.length, insert: source } });
          }
          return "done";
        });
      }
      if (language === "yaml" || language === "json_schema_yaml") {
        if (!formatYaml) return "skipped";
        return formatYaml(current).then(({ text, error }) => {
          if (error !== undefined) return error;
          if (typeof text !== "string") return "failed";
          if (view.state.readOnly || view.state.doc.toString() !== current) return "skipped";
          if (text !== current) {
            view.dispatch({ changes: { from: 0, to: current.length, insert: text } });
          }
          return "done";
        });
      }
      const formatted = formatJsonTemplate(current);
      if (formatted === null) return "invalid";
      if (formatted !== current) {
        view.dispatch({ changes: { from: 0, to: current.length, insert: formatted } });
      }
      return "done";
    },
    // The find box's term and the match to make current (`find.js`):
    // {total, index}. Only with `onFound`.
    find(term, index) {
      return onFound ? findInView(view, term, index) : { total: 0, index: 0 };
    },
    setDark(flag) {
      view.dispatch({ effects: themeConf.reconfigure(themeExtension(flag)) });
    },
    // A list of paths or names, or, for an OpenAPI document, an object
    // ({dependencies, schemas}), which has no field tree.
    setFields(paths) {
      rawFields = paths || [];
      fieldTree = buildFieldTree(Array.isArray(paths) ? paths : []);
    },
    // The Text layout's schema (pipeline_completions.js), for completion
    // and hover.
    setSchema(value) {
      pipelineSchema = value || {};
    },
    // The cursor's offset.
    cursor() {
      return view.state.selection.main.head;
    },
    // Opens the completion list again if the editor has the focus and the
    // cursor is still at `pos`, where completion asked for what has now
    // arrived (a `need`).
    completeAgain(pos) {
      if (view.hasFocus && view.state.selection.main.head === pos) startCompletion(view);
    },
    // The text around the cursor, for a suggestion: {before, after, pos}.
    suggestionContext() {
      const pos = view.state.selection.main.head;
      return { before: view.state.sliceDoc(0, pos), after: view.state.sliceDoc(pos), pos };
    },
    // Shows `text` as the suggestion at `pos` (the cursor still there),
    // or drops the one shown when `text` is null.
    showSuggestion(text, pos) {
      const ghost = text && pos === view.state.selection.main.head ? { text, pos } : null;
      view.dispatch({ effects: setGhostEffect.of(ghost) });
      return ghost !== null;
    },
    // The others' carets: [{participant_id, name, color, offset}], replacing
    // the ones drawn.
    setRemoteCarets(carets) {
      view.dispatch({ effects: setRemoteCaretsEffect.of(Array.isArray(carets) ? carets : []) });
    },
    // The Text layouts' marks (`textMarks`), replacing the ones drawn;
    // `onSeen` gets a "changed" flag's keys when it is clicked.
    setTextMarks(marks, onSeen) {
      const list = Array.isArray(marks) ? marks : [];
      view.dispatch({ effects: setTextMarksEffect.of(textMarkDecorations(list, view.state.doc, onSeen)) });
    },
    // One error marker on `line` (1-based) with `message`, or none.
    setError(line, message) {
      // A language that lints itself keeps its marks while the server
      // reports nothing.
      if ((language === "json_schema" || language === "json_schema_yaml") && !(line && message)) return;
      const diagnostics = [];
      if (line && message && line >= 1 && line <= view.state.doc.lines) {
        const { from, to } = view.state.doc.line(line);
        diagnostics.push({ from, to, severity: "error", message });
      }
      view.dispatch(setDiagnostics(view.state, diagnostics));
    },
    // Markers for `diagnostics`, [{line (1-based), severity, message}],
    // each over its whole line, replacing the ones shown; in the Text
    // layout each message is also written out at its line's end. A line past the
    // end (the text changed since they were worked out) is dropped.
    setDiagnosticsList(diagnostics) {
      if (language === "json_schema_yaml") {
        serverDiagnostics = Array.isArray(diagnostics) ? diagnostics : [];
        forceLinting(view);
        return;
      }
      const doc = view.state.doc;
      const marks = (Array.isArray(diagnostics) ? diagnostics : [])
        .filter((d) => Number.isInteger(d.line) && d.line >= 1 && d.line <= doc.lines && d.message)
        .map((d) => {
          const { from, to } = doc.line(d.line);
          return { from, to, severity: d.severity === "warning" ? "warning" : "error", message: d.message };
        })
        .sort((a, b) => a.from - b.from);
      view.dispatch(setDiagnostics(view.state, marks));
      if (TEXT_LANGUAGES[language]) {
        view.dispatch({ effects: setNotesEffect.of(noteDecorations(marks, doc)) });
      }
    },
    destroy() {
      parent.removeEventListener("keydown", stopEscape);
      document.removeEventListener("fullscreenchange", onFullscreen);
      view.destroy();
    },
  };
}

// Pasting JSON into a YAML text (lua_editor/paste_json.js): the paste is
// held, `convert(text)` asks the server for the YAML, and its answer goes
// where the paste would have, placed by `pasteEdit`, as an edit of the
// user's. A text that changed meanwhile takes it at its selection then;
// anything but {yaml} (an error, no answer) pastes the text as it is.
function pasteJsonHandler(convert) {
  return EditorView.domEventHandlers({
    paste(event, view) {
      if (view.state.readOnly || !event.clipboardData) return false;
      const text = event.clipboardData.getData("text/plain");
      if (!pastedJson(text)) return false;
      event.preventDefault();

      const before = view.state.doc;
      const sel = view.state.selection.main;
      const insert = (reply) => {
        if (!view.dom.isConnected || view.state.readOnly) return;
        const doc = view.state.doc;
        const { from, to } = doc.eq(before) ? sel : view.state.selection.main;
        const change =
          reply && typeof reply.yaml === "string"
            ? pasteEdit(doc.toString(), from, to, reply.yaml)
            : { from, to, insert: text };
        view.dispatch({
          changes: change,
          selection: { anchor: change.from + change.insert.length },
          userEvent: "input.paste",
          scrollIntoView: true,
        });
      };

      Promise.resolve()
        .then(() => convert(text))
        .then(insert, (err) => {
          console.error("LuaEditor: pasted JSON not converted", err);
          insert(null);
        });
      return true;
    },
  });
}

// The OpenAPI document's completion (lua_editor/openapi_core.js) as a
// CodeMirror source. A list opens by itself once a word is begun, after a
// key's colon or a new list item's dash; elsewhere it waits for Ctrl+Space.
function openapiSource(getNames) {
  return (context) => {
    const result = openapiCompletions(context.state.doc.toString(), context.pos, { names: getNames() });
    if (!result) return null;
    if (!context.explicit && result.from === context.pos) {
      const line = context.state.doc.lineAt(context.pos);
      const before = line.text.slice(0, context.pos - line.from);
      if (!/(?::|^\s*-)\s$/.test(before)) return null;
    }
    return { from: result.from, to: result.to, options: result.options, validFor: /^["']?[\w$./:#{}-]*$/ };
  };
}

// The room left beside the completion list for the highlighted row's
// description (tooltipExtension; CodeMirror needs 400px there).
const COMPLETION_INFO_ROOM = 410;
// The narrowest list worth that room; a narrower editor's list takes the
// whole text's width.
const COMPLETION_MIN_WIDTH = 300;

// The completion list and the hover docs are drawn outside the editor, in
// <body>: an ancestor that clips (the Script step's source box, whose
// bottom-edge resize needs overflow: hidden; a modal panel) would otherwise
// cut them down to a strip. In fullscreen they go in the fullscreen element.
//
// The space they may take is the text's width (the editor less its line
// numbers, which a list over them would cover) and the window's height. The
// completion list starts at the text's left edge; where the editor is wide
// enough it leaves COMPLETION_INFO_ROOM beside it for the description of the
// highlighted row: CodeMirror puts it beside the list only with 400px
// free there, and else draws it over the list's rows. Only the focused
// editor shows one, so the width can live on <html>.
function tooltipExtension() {
  return tooltips({
    parent: document.fullscreenElement || document.body,
    tooltipSpace(view) {
      const box = view.dom.getBoundingClientRect();
      const gutters = view.dom.querySelector(".cm-gutters");
      const left = gutters ? gutters.getBoundingClientRect().right : box.left;
      const text = box.right - left;
      const width = text - COMPLETION_INFO_ROOM >= COMPLETION_MIN_WIDTH ? text - COMPLETION_INFO_ROOM : text;
      document.documentElement.style.setProperty("--alternera-completion-width", `${width}px`);
      return { top: 0, bottom: window.innerHeight, left, right: box.right };
    },
  });
}

// A completion row cut short by the list's width gets its whole text
// (label and detail) as its title, set on hover since the list redraws its
// rows as it filters.
function completionRowTitles(event) {
  const row = event.target.closest?.(".cm-tooltip-autocomplete li");
  if (!row) return;
  if (row.scrollWidth <= row.clientWidth) {
    row.removeAttribute("title");
    return;
  }
  const parts = Array.from(row.querySelectorAll(".cm-completionLabel, .cm-completionDetail"), (el) =>
    el.textContent.trim(),
  );
  row.title = parts.filter(Boolean).join(" ");
}

document.addEventListener("mouseover", completionRowTitles);

// The editor's own languages a format worker formats, and the syntax it is
// told: Script's Lua, as Luerl runs Lua 5.3, by StyLua
// (assets/js/lua_format_worker.js). A registered language
// (lua_editor/registered_modes.js) is formatted by the worker its step
// editor names in `data-format-worker-src`, told its `formatSyntax`
// ("default" without one): the Lua 5.4 step's StyLua with "lua54", the
// JavaScript step's assets/js/js_format_worker.js.
const WORKER_FORMATTED = { lua: "lua53", lua_mock: "lua53" };

// The languages this editor knows itself, besides TEXT_LANGUAGES; any other
// is a registered one or plain text.
const OWN_LANGUAGES = new Set(["lua", "lua_mock", "json_template", "json_schema", "json_schema_yaml", "yaml"]);

// One worker per worker URL per page, started the first time its language
// is formatted. Resolves to {source}, or {error} with "invalid" (the
// formatter could not parse it) or "failed" (it could not run).
const formatWorkers = new Map();
let formatSeq = 0;

function formatWorker(workerSrc) {
  const known = formatWorkers.get(workerSrc);
  if (known) return known;
  // The constructor throws when the page may not start it (a CSP
  // worker-src, a bad URL): that is a formatter that could not run.
  let worker;
  try {
    worker = new Worker(workerSrc);
  } catch (err) {
    console.error("LuaEditor: could not start the format worker", err);
    return null;
  }
  const entry = { worker, pending: new Map() };
  worker.onmessage = ({ data }) => {
    const resolve = entry.pending.get(data.id);
    entry.pending.delete(data.id);
    if (resolve) resolve(data);
  };
  worker.onerror = (event) => {
    console.error("LuaEditor: the format worker failed", event.message || event);
    for (const resolve of entry.pending.values()) resolve({ error: "failed" });
    entry.pending.clear();
    worker.terminate();
    formatWorkers.delete(workerSrc);
  };
  formatWorkers.set(workerSrc, entry);
  return entry;
}

function formatInWorker(workerSrc, source, syntax) {
  const entry = formatWorker(workerSrc);
  if (!entry) return Promise.resolve({ error: "failed" });
  const id = ++formatSeq;
  return new Promise((resolve) => {
    entry.pending.set(id, resolve);
    entry.worker.postMessage({ id, source, syntax });
  });
}

function readOnlyExtension(flag) {
  return [EditorState.readOnly.of(flag), EditorView.editable.of(!flag)];
}

window.AlterneraLuaEditor = { create, createMarkdown };
