// YamlText: the Text layouts, a document as YAML in a CodeMirror editor
// (the lua_editor.js bundle, loaded as the LuaEditor hook loads it): a
// pipeline's (PipelinesLive.Editor.TextMode, `data-language="pipeline_yaml"`,
// `data-events="pipeline_text"`) and a test's (TestsLive.Editor.TextMode,
// `"test_yaml"`, `"test_text"`), and a pipeline test's on the flow
// (Workbench.PipelineTestEditor, `"test_yaml"`, `"pipeline_test_text"`),
// and a Camel step's routes written here (PluginHosts.StepEditor,
// `"camel_yaml"`, `"written_routes"`).
// `<events>` below is the element's
// data-events, which names every event both ways.
//
// The hook's element is phx-update="ignore": the server renders the text
// once, into the <textarea>, which stays as the editor until the bundle has
// loaded (or if it fails to) and is then hidden. After that:
//   browser → server: the text, 400 ms after the last change, as
//     "<events>_change" {text} to the editor component;
//   server → browser: "<events>:diagnostics" {id, diagnostics} marks
//     the lines the text's errors and warnings are on (the server's answer
//     to a change), and "<events>:set" {id, text} replaces the text
//     (another member of the draft changed it, or the hook just opened);
//     "<events>:schema" {id, schema} brings what completion and
//     hover offer (with `merge: true`, keys to put into the schema it
//     has: a Camel step's input rows changed; with `at` and `value`, one
//     value put at that path in it: a database a Camel step's completion
//     asked for with "<events>_describe" {bean, table | procedure}, sent
//     once per request, or again after NEED_RETRY_MS, until a full schema
//     replaces it; the completion list opens again when an answer that is
//     no error arrives while the cursor is where it asked). Both are asked for once, with "<events>_open",
//     when the hook mounts: the text the element was rendered with can be
//     the stored pipeline's, from before the page joined the draft's
//     editing session. A replacement that arrives
//     while a change of ours waits to go out is dropped: ours goes out and
//     wins, as a change on the cards does.
// data-read-only on the element (patched: only its children are ignored)
// makes the editor read only, and data-aria-invalid and
// data-aria-describedby go to the editing element (and the textarea) as
// aria-invalid and aria-describedby: a save error on the text.
//
// The lines the selection covers go out as the DOM event
// "alternera:code-lines" {from, to} on the element (bubbling), for the
// assistant's place (assets/js/assistant_place.js).
//
// "<events>:marks" {id, marks} draws where the others in the draft are and
// what an agent changed on their lines (AlterneraProxyWeb.EditingTextMarks);
// a "changed" flag's click is its Seen: "editing_mark_seen" {keys}, kept in
// this browser as the marks seen on the cards are.
//
// Suggestions (data-ai, Assistant.Completion): Alt+\ in the editor or the
// Suggest button (the element's id + "-suggest") sends
// "<events>_suggest" {before, after, request} for the cursor; the
// answer, "<events>:suggestion" {id, request, text | error}, is shown
// as ghost text when it answers the last request and the text and the
// cursor are as they were. The status (id + "-suggest-status") says what
// is going on.

import { colourOf, saveSeenMarks } from "./editing_focus";
import { loadEditor } from "./lua_editor";

const DEBOUNCE_MS = 400;
const BEFORE_CHARS = 8000;
const AFTER_CHARS = 3000;
// How long a need waits before it is sent again (the step editor lets a
// failed describe through again after the same time).
const NEED_RETRY_MS = 10000;

function isDark() {
  return document.documentElement.getAttribute("data-theme") === "dark";
}

// `object` with `value` at `path` (an array of keys), copied along the
// path and creating the objects it lacks.
export function setIn(object, path, value) {
  if (path.length === 0) return value;
  const [key, ...rest] = path;
  const inner = object && typeof object === "object" ? object[key] : undefined;
  return { ...(object || {}), [key]: setIn(inner, rest, value) };
}

export default {
  mounted() {
    this.events = this.el.dataset.events || "pipeline_text";
    this.textarea = this.el.querySelector("textarea");
    this.timer = null;
    this.syncAria();

    this.handleEvent(`${this.events}:diagnostics`, ({ id, diagnostics }) => {
      if (id !== this.el.id || !this.editor) return;
      this.editor.setDiagnosticsList(diagnostics);
    });

    // A need's JSON → when it was last sent.
    this.needs = new Map();
    this.askedAt = null;

    this.handleEvent(`${this.events}:schema`, ({ id, schema, merge, at, value }) => {
      if (id !== this.el.id) return;
      if (at) {
        this.schema = setIn(this.schema || {}, at, value);
      } else if (merge) {
        this.schema = { ...(this.schema || {}), ...schema };
      } else {
        this.schema = schema;
        this.needs = new Map();
      }
      if (this.editor) {
        this.editor.setSchema(this.schema);
        const failed = value && typeof value === "object" && "error" in value;
        if (at && !failed && this.askedAt !== null) this.editor.completeAgain(this.askedAt);
      }
    });

    this.handleEvent(`${this.events}:set`, ({ id, text }) => {
      if (id !== this.el.id || this.timer) return;
      this.textarea.value = text;
      // The marks were the old text's: the server sends the new one's with
      // its next answer to a change.
      if (this.editor) {
        this.editor.setDoc(text);
        this.editor.setDiagnosticsList([]);
      }
    });

    this.handleEvent(`${this.events}:marks`, ({ id, marks }) => {
      if (id !== this.el.id) return;
      this.marks = marks;
      this.drawMarks();
    });

    this.requests = 0;
    this.pending = null;

    this.handleEvent(`${this.events}:suggestion`, (answer) => {
      if (answer.id !== this.el.id) return;
      this.suggested(answer);
    });

    this.onSuggestClick = (event) => {
      if (event.target.closest(`#${CSS.escape(this.el.id)}-suggest`)) this.suggest();
    };
    document.addEventListener("click", this.onSuggestClick);

    this.onInput = () => this.changed(this.textarea.value);
    this.textarea.addEventListener("input", this.onInput);

    this.pushEventTo(this.el, `${this.events}_open`, {});

    loadEditor(this.el.dataset.editorSrc)
      .then((lib) => this.open(lib))
      .catch((err) => console.error("YamlText:", err));
  },

  // What completion lacks: asked of the server once, or again after
  // NEED_RETRY_MS (an answer that failed in a way that may pass), until
  // the schema is replaced; the server keeps its own count.
  need(need) {
    if (this.editor) this.askedAt = this.editor.cursor();
    const key = JSON.stringify(need);
    const sent = this.needs.get(key);
    if (sent !== undefined && Date.now() - sent < NEED_RETRY_MS) return;
    this.needs.set(key, Date.now());
    this.pushEventTo(this.el, `${this.events}_describe`, need);
  },

  open(lib) {
    const parent = document.getElementById(this.el.dataset.editorParent);
    if (this.gone || !lib || !parent || this.editor) return;

    this.editor = lib.create({
      parent,
      doc: this.textarea.value,
      readOnly: this.readOnly(),
      fields: [],
      isDark: isDark(),
      labelledBy: null,
      label: this.textarea.getAttribute("aria-label"),
      language: this.el.dataset.language || "pipeline_yaml",
      schema: this.schema,
      onChange: (doc) => this.changed(doc),
      onSuggest: () => this.suggest(),
      onNeed: (need) => this.need(need),
      onLines: (lines) => {
        this.el.dispatchEvent(new CustomEvent("alternera:code-lines", { bubbles: true, detail: lines }));
      },
    });

    this.textarea.hidden = true;
    this.syncAria();
    this.drawMarks();

    this.themeObserver = new MutationObserver(() => this.editor.setDark(isDark()));
    this.themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });
  },

  readOnly() {
    return this.el.dataset.readOnly === "true";
  },

  drawMarks() {
    if (!this.editor || !this.marks) return;
    const marks = this.marks.map((mark) => ({ ...mark, css: colourOf(mark.color) }));
    this.editor.setTextMarks(marks, (keys) => {
      saveSeenMarks(keys);
      this.pushEventTo(this.el, "editing_mark_seen", { keys });
    });
  },

  status(text) {
    const status = document.getElementById(`${this.el.id}-suggest-status`);
    if (status) status.textContent = text || "";
  },

  // Asks for a suggestion at the cursor.
  suggest() {
    if (!this.editor || this.el.dataset.ai !== "true" || this.readOnly()) return;
    const { pos, ...around } = this.editor.suggestionContext();
    // What the server sends the model of it (Assistant.Completion's
    // @before_chars, @after_chars): no more goes over the socket.
    const before = around.before.slice(-BEFORE_CHARS);
    const after = around.after.slice(0, AFTER_CHARS);
    this.requests += 1;
    this.pending = { request: this.requests, pos, doc: around.before + around.after };
    this.status("Asking the assistant…");
    this.pushEventTo(this.el, `${this.events}_suggest`, { before, after, request: this.requests });
  },

  suggested({ request, text, error }) {
    const pending = this.pending;
    if (!pending || request !== pending.request) return;
    this.pending = null;

    if (error) return this.status(error);
    if (!this.editor || this.editor.getDoc() !== pending.doc) return this.status("");
    if (!text || text.trim() === "") return this.status("No suggestion here.");
    this.status(this.editor.showSuggestion(text, pending.pos) ? "Tab to take it, Esc to drop it." : "");
  },

  changed(text) {
    this.textarea.value = text;
    if (!this.pending) this.status("");
    clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.timer = null;
      this.pushEventTo(this.el, `${this.events}_change`, { text: this.textarea.value });
    }, DEBOUNCE_MS);
  },

  updated() {
    if (this.editor) this.editor.setReadOnly(this.readOnly());
    this.syncAria();
  },

  // The element's data-aria-* on what a screen reader focuses.
  syncAria() {
    const targets = [this.textarea, this.el.querySelector(".cm-content")].filter(Boolean);
    for (const name of ["invalid", "describedby"]) {
      const value = this.el.dataset[`aria${name[0].toUpperCase()}${name.slice(1)}`];
      for (const target of targets) {
        if (value) target.setAttribute(`aria-${name}`, value);
        else target.removeAttribute(`aria-${name}`);
      }
    }
  },

  destroyed() {
    this.gone = true;
    clearTimeout(this.timer);
    document.removeEventListener("click", this.onSuggestClick);
    this.textarea.removeEventListener("input", this.onInput);
    if (this.themeObserver) this.themeObserver.disconnect();
    if (this.editor) this.editor.destroy();
    this.editor = null;
  },
};
