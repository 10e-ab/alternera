// The Markdown editor of a long text edited in place or written in a
// composer (the ProseEdit hook, hooks/prose_edit.js, on
// RecordPage.prose_field/1): CodeMirror 6 with
// the Markdown language of @codemirror/lang-markdown (GitHub's tables and
// strikethrough), drawn in the prose font so the text looks as it will
// read. The marks (`**`, `##`, backticks, `|`) stay but are dimmed;
// headings, bold, italic, code, links and list markers look like
// themselves. Lines wrap. Pasting is CodeMirror's own, plain text.
//
// Keys: Mod-B bold, Mod-I italic, Mod-E code, Mod-K the link popover
// (onLink), Tab and Shift-Tab move a list item in and out (elsewhere Tab
// moves the focus on), Enter on a list or quote line continues it
// (lang-markdown's insertNewlineContinueMarkup), Escape calls onEscape,
// Mod-Enter onSubmit (a composer's send). onChange hears every change of
// the text; setPlaceholder changes the placeholder in place.
// The toolbar's buttons run the same commands through run(name).
//
// Published as window.AlterneraLuaEditor.createMarkdown by lua_editor.js.
import { Compartment, EditorState, Prec } from "@codemirror/state";
import {
  EditorView,
  keymap,
  drawSelection,
  highlightActiveLine,
  placeholder as placeholderText,
  Decoration,
  ViewPlugin,
} from "@codemirror/view";
import { syntaxHighlighting, HighlightStyle, syntaxTree } from "@codemirror/language";
import { defaultKeymap, history, historyKeymap } from "@codemirror/commands";
import { markdownLanguage, markdownKeymap } from "@codemirror/lang-markdown";
import { tags } from "@lezer/highlight";
import { toggleInline, toggleLinePrefix, insertTable, linkAt, applyLink, indentListItem, formatsOf } from "./markdown_commands";

const MONO = 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace';

// Colours from the record page's custom properties, so light and dark
// follow the page with no theme switch here.
const highlight = HighlightStyle.define([
  { tag: tags.processingInstruction, color: "var(--alternera-page-muted)", opacity: "0.55" },
  // Headings in the accent and larger than the text, so the sections of a
  // long answer stand apart while it is edited.
  { tag: tags.heading1, fontSize: "19px", fontWeight: "650", color: "var(--alternera-page-accent)" },
  { tag: tags.heading2, fontSize: "17.5px", fontWeight: "650", color: "var(--alternera-page-accent)" },
  { tag: [tags.heading3, tags.heading4, tags.heading5, tags.heading6], fontSize: "16px", fontWeight: "650", color: "var(--alternera-page-accent)" },
  { tag: tags.strong, fontWeight: "650" },
  { tag: tags.emphasis, fontStyle: "italic" },
  { tag: tags.strikethrough, textDecoration: "line-through" },
  { tag: tags.link, color: "var(--alternera-page-accent)", textDecoration: "underline", textUnderlineOffset: "2px" },
  { tag: tags.url, color: "var(--alternera-page-muted)" },
  { tag: tags.quote, color: "var(--alternera-page-muted)" },
  { tag: tags.monospace, fontFamily: MONO, fontSize: "0.86em" },
  { tag: tags.contentSeparator, color: "var(--alternera-page-muted)" },
]);

const theme = EditorView.theme({
  "&": { color: "var(--alternera-page-text)", backgroundColor: "transparent", fontSize: "15px" },
  "&.cm-focused": { outline: "none" },
  ".cm-scroller": { fontFamily: "inherit", lineHeight: "1.65" },
  // The page sets the height through the variable: this theme is not in
  // a CSS layer, so a rule of app.css cannot override it.
  ".cm-content": {
    padding: "10px 0 12px",
    minHeight: "var(--alternera-md-min-height, calc(5 * 1.65em))",
    caretColor: "var(--alternera-page-text)",
  },
  ".cm-line": { padding: "0 14px" },
  ".cm-activeLine": { backgroundColor: "color-mix(in srgb, var(--alternera-page-accent) 7%, transparent)" },
  ".cm-placeholder": { color: "var(--alternera-page-muted)" },
  "&.cm-focused .cm-selectionBackground, .cm-selectionBackground, ::selection": {
    backgroundColor: "color-mix(in srgb, var(--alternera-page-accent) 25%, transparent)",
  },
  ".cm-md-code": { padding: "1px 3px", borderRadius: "4px", backgroundColor: "var(--alternera-page-soft)" },
  ".cm-md-list, .cm-md-list *": { color: "var(--alternera-page-accent) !important", fontWeight: "600", opacity: "1 !important" },
  ".cm-md-mono": { fontFamily: MONO, fontSize: "13px" },
  // Space above a heading (none on the first line), and a list item's
  // wrapped lines hung under its text rather than under the dash.
  ".cm-md-heading": { paddingTop: "10px" },
  ".cm-md-heading:first-child": { paddingTop: "0" },
  ".cm-md-item": { paddingLeft: "calc(14px + 1.1em) !important", textIndent: "-1.1em" },
});

const listMark = Decoration.mark({ class: "cm-md-list" });
const inlineCode = Decoration.mark({ class: "cm-md-code" });
const monoLine = Decoration.line({ class: "cm-md-mono" });
const headingLine = Decoration.line({ class: "cm-md-heading" });
const itemLine = Decoration.line({ class: "cm-md-item" });

// The list markers in the accent, inline code on a soft ground, and the
// lines of a table or a code block in a monospace font, so their columns
// line up: decorations from the syntax tree of what is in view.
function blockDecorations(view) {
  const marks = [];
  const lines = new Set();
  const lineMarks = new Map();
  for (const { from, to } of view.visibleRanges) {
    syntaxTree(view.state).iterate({
      from,
      to,
      enter(node) {
        if (/^ATXHeading\d$/.test(node.name)) {
          lineMarks.set(view.state.doc.lineAt(node.from).from, headingLine);
        } else if (node.name === "ListItem") {
          const line = view.state.doc.lineAt(node.from);
          // Only a line the item starts at its dash: a nested item keeps
          // its own indent.
          if (line.from === node.from) lineMarks.set(line.from, itemLine);
        }
        if (node.name === "ListMark") marks.push(listMark.range(node.from, node.to));
        else if (node.name === "InlineCode") marks.push(inlineCode.range(node.from, node.to));
        else if (node.name === "Table" || node.name === "FencedCode" || node.name === "CodeBlock") {
          const first = view.state.doc.lineAt(node.from).number;
          const last = view.state.doc.lineAt(node.to).number;
          for (let n = first; n <= last; n++) lines.add(view.state.doc.line(n).from);
          return node.name !== "Table";
        }
      },
    });
  }
  for (const from of lines) marks.push(monoLine.range(from));
  for (const [from, deco] of lineMarks) if (!lines.has(from)) marks.push(deco.range(from));
  return Decoration.set(marks, true);
}

const blocks = ViewPlugin.fromClass(
  class {
    constructor(view) {
      this.decorations = blockDecorations(view);
    }
    update(update) {
      if (update.docChanged || update.viewportChanged || syntaxTree(update.startState) !== syntaxTree(update.state)) {
        this.decorations = blockDecorations(update.view);
      }
    }
  },
  { decorations: (plugin) => plugin.decorations },
);

// The names of the syntax nodes around the caret, innermost first.
function nodeNamesAt(state) {
  const names = [];
  const pos = state.selection.main.head;
  for (let node = syntaxTree(state).resolveInner(pos, -1); node; node = node.parent) names.push(node.name);
  return names;
}

export function createMarkdown({ parent, doc, label, placeholder, onEscape, onLink, onFormats, onChange, onSubmit }) {
  let lastFormats = "";
  // The placeholder can change (a composer's follows what is being
  // written: a note, a question, what someone said).
  const placeholderSlot = new Compartment();
  let shownPlaceholder = placeholder;

  const command = (name) => (view) => {
    const spec = commandSpec(view.state, name);
    if (!spec) return false;
    view.dispatch(spec);
    return true;
  };

  const extensions = [
        history(),
        drawSelection(),
        highlightActiveLine(),
        EditorView.lineWrapping,
        // The language alone, not markdown(): that one embeds the HTML
        // mode (lang-html, with CSS and JavaScript, some 85 KB gzipped)
        // for tags in the text, which are shown as text here anyway, and
        // turns a pasted address into a link, where paste is plain text.
        markdownLanguage,
        syntaxHighlighting(highlight),
        blocks,
        theme,
        placeholderSlot.of(placeholder ? placeholderText(placeholder) : []),
        EditorView.contentAttributes.of({ "aria-label": label || "Text", "aria-multiline": "true" }),
        Prec.high(
          keymap.of([
            { key: "Mod-b", run: command("bold") },
            { key: "Mod-i", run: command("italic") },
            { key: "Mod-e", run: command("code") },
            {
              key: "Mod-k",
              run: () => {
                if (onLink) onLink();
                return true;
              },
            },
            {
              // A composer's send (its form's submit button).
              key: "Mod-Enter",
              run: () => {
                if (!onSubmit) return false;
                onSubmit();
                return true;
              },
            },
            { key: "Tab", run: command("indent") },
            { key: "Shift-Tab", run: command("dedent") },
            {
              key: "Escape",
              run: () => {
                if (onEscape) onEscape();
                return true;
              },
            },
          ]),
        ),
        keymap.of([...markdownKeymap, ...defaultKeymap, ...historyKeymap]),
        EditorView.updateListener.of((update) => {
          if (onChange && update.docChanged) onChange(update.state.doc.toString());
        }),
        EditorView.updateListener.of((update) => {
          if (!onFormats || !(update.selectionSet || update.docChanged || update.focusChanged)) return;
          const formats = [...formatsOf(nodeNamesAt(update.state))].sort();
          const key = formats.join(" ");
          if (key === lastFormats) return;
          lastFormats = key;
          onFormats(new Set(formats));
        }),
  ];

  const view = new EditorView({ parent, state: EditorState.create({ doc, extensions }) });

  return {
    view,
    getDoc: () => view.state.doc.toString(),
    // A new text starts a new state: undo does not reach the text of an
    // earlier editing.
    setDoc(text) {
      lastFormats = "";
      view.setState(EditorState.create({ doc: text, extensions }));
      // The bar's pressed buttons follow the new text's start.
      if (onFormats) onFormats(new Set(formatsOf(nodeNamesAt(view.state))));
      if (shownPlaceholder !== placeholder) this.setPlaceholder(shownPlaceholder);
    },
    setPlaceholder(text) {
      shownPlaceholder = text;
      view.dispatch({ effects: placeholderSlot.reconfigure(text ? placeholderText(text) : []) });
    },
    focus(atEnd) {
      view.focus();
      if (atEnd) view.dispatch({ selection: { anchor: view.state.doc.length }, scrollIntoView: true });
    },
    hasFocus: () => view.hasFocus,
    // A toolbar button: "bold", "italic", "code", "heading", "bullet",
    // "ordered", "quote" or "table".
    run(name) {
      command(name)(view);
      view.focus();
    },
    // What the link popover starts from: {from, to, text, url}.
    linkTarget: () => linkAt(view.state),
    // Where the popover goes: the caret's place on the screen.
    caretCoords: () => view.coordsAtPos(view.state.selection.main.head),
    applyLink(range, text, url) {
      view.dispatch(applyLink(view.state, range, text, url));
      view.focus();
    },
    destroy: () => view.destroy(),
  };
}

function commandSpec(state, name) {
  switch (name) {
    case "bold":
      return toggleInline(state, "**");
    case "italic":
      return toggleInline(state, "*");
    case "code":
      return toggleInline(state, "`");
    case "heading":
    case "bullet":
    case "ordered":
    case "quote":
      return toggleLinePrefix(state, name);
    case "table":
      return insertTable(state);
    case "indent":
      return indentListItem(state, true);
    case "dedent":
      return indentListItem(state, false);
    default:
      return null;
  }
}
