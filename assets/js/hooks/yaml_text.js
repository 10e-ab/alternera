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
// The find box over it (the EditorFind hook, `<.editor_find>` naming this
// element) sends "code-editor:find" {term, index} to the element; the
// matches come back as "code-editor:found" {total, index} on it, and
// Ctrl/Cmd+F in the editor as "code-editor:find-key" {selected}, and
// "code-editor:ready" once the editor is up, as the LuaEditor hook does on
// its textarea (lua_editor/find.js).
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
// Suggestions (data-ai, Assistant.Completion): Alt+\ in the editor, or,
// with Suggest mode on (the switch, the element's id + "-suggest", kept in
// this browser under SUGGEST_MODE_KEY), a pause of SUGGEST_PAUSE_MS in
// typing with the cursor at a line's end, sends "<events>_suggest"
// {before, after, request} for the cursor; the answer,
// "<events>:suggestion" {id, request, text | error}, is shown as ghost text
// when it answers the last request and the text and the cursor are as they
// were. The status (id + "-suggest-status") says what is going on; a
// request of the mode's own says nothing when there is no suggestion.

import { colourOf, saveSeenMarks } from "./editing_focus";
import { loadEditor } from "./lua_editor";

const DEBOUNCE_MS = 400;
const SUGGEST_PAUSE_MS = 1200;
const SUGGEST_MODE_KEY = "alternera-text-suggest-mode";
// How long a suggestion is waited for. The server answers every request,
// an error included, but not one sent before the socket dropped: past this
// the request is given up, so Suggest mode does not wait on it for good.
const SUGGEST_GIVE_UP_MS = 60_000;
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

// Suggest mode as this browser keeps it; off where storage is not there.
function readSuggestMode() {
  try {
    return window.localStorage.getItem(SUGGEST_MODE_KEY) === "on";
  } catch (_err) {
    return false;
  }
}

function writeSuggestMode(on) {
  try {
    window.localStorage.setItem(SUGGEST_MODE_KEY, on ? "on" : "off");
  } catch (_err) {
    // A private window or blocked storage: the mode lasts for the page.
  }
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
      if (event.target.closest(`#${CSS.escape(this.el.id)}-suggest`)) this.setSuggestMode(!this.suggestMode);
    };
    document.addEventListener("click", this.onSuggestClick);
    this.setSuggestMode(readSuggestMode(), false);

    this.onInput = () => this.changed(this.textarea.value);
    this.textarea.addEventListener("input", this.onInput);

    this.onFind = (event) => {
      const { term, index } = event.detail || {};
      if (this.editor) this.editor.find(term, index);
    };
    this.el.addEventListener("code-editor:find", this.onFind);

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
      onFound: (found) => this.findEvent("code-editor:found", found),
      onFindKey: (selected) => this.findEvent("code-editor:find-key", { selected }),
    });

    this.textarea.hidden = true;
    this.findEvent("code-editor:ready", {});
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

  // Suggest mode on or off: the switch shows it (set through LiveView's
  // JS, so a patch keeps it), and a pause in typing asks once it is on.
  setSuggestMode(on, remember = true) {
    this.suggestMode = on && this.el.dataset.ai === "true" && !this.readOnly();
    const toggle = document.getElementById(`${this.el.id}-suggest`);
    if (toggle) this.js().setAttribute(toggle, "aria-checked", String(this.suggestMode));
    if (!this.suggestMode) clearTimeout(this.pauseTimer);
    if (remember) writeSuggestMode(this.suggestMode);
  },

  // Suggest mode: a suggestion once typing pauses, while the editor has the
  // focus, nothing is on its way, and the cursor is at its line's end (a
  // new line included), where text is being written rather than edited.
  pauseSuggest() {
    clearTimeout(this.pauseTimer);
    if (!this.suggestMode) return;
    this.pauseTimer = setTimeout(() => {
      if (!this.editor || this.pending || !this.editor.hasFocus()) return;
      const { after } = this.editor.suggestionContext();
      if (!/^[ \t]*(\n|$)/.test(after)) return;
      this.suggest(true);
    }, SUGGEST_PAUSE_MS);
  },

  // The Suggest label's spinner, in place of its sparkles, while a
  // suggestion is on its way (set through LiveView's JS, so a patch keeps it).
  busy(on) {
    const label = document.getElementById(`${this.el.id}-suggest-label`);
    if (label) this.js().setAttribute(label, "data-busy", String(on));
  },

  // To the find box (the EditorFind hook), which hears it at the document.
  findEvent(name, detail) {
    this.el.dispatchEvent(new CustomEvent(name, { bubbles: true, detail }));
  },

  // Asks for a suggestion at the cursor; `auto` for Suggest mode's own.
  suggest(auto = false) {
    if (!this.editor || this.el.dataset.ai !== "true" || this.readOnly()) return;
    const { pos, ...around } = this.editor.suggestionContext();
    // What the server sends the model of it (Assistant.Completion's
    // @before_chars, @after_chars): no more goes over the socket.
    const before = around.before.slice(-BEFORE_CHARS);
    const after = around.after.slice(0, AFTER_CHARS);
    this.requests += 1;
    this.pending = { request: this.requests, pos, doc: around.before + around.after, auto };
    clearTimeout(this.giveUpTimer);
    this.giveUpTimer = setTimeout(() => this.giveUp(), SUGGEST_GIVE_UP_MS);
    this.busy(true);
    this.status(auto ? "Suggesting…" : "Asking the assistant…");
    this.pushEventTo(this.el, `${this.events}_suggest`, { before, after, request: this.requests });
  },

  suggested({ request, text, error }) {
    const pending = this.pending;
    if (!pending || request !== pending.request) return;
    this.pending = null;
    clearTimeout(this.giveUpTimer);
    this.busy(false);

    if (error) return this.status(error);
    if (!this.editor || this.editor.getDoc() !== pending.doc) {
      // Typed on while it was on its way: the pause that came meanwhile
      // found it pending and asked nothing, so Suggest mode asks again for
      // the text as it is now.
      this.status("");
      return this.pauseSuggest();
    }
    if (!text || text.trim() === "") return this.status(pending.auto ? "" : "No suggestion here.");
    this.status(this.editor.showSuggestion(text, pending.pos) ? "Tab to take it, Esc to drop it." : "");
  },

  // The suggestion on its way is no longer waited for: it took too long,
  // or the socket dropped and its answer will not come.
  giveUp() {
    clearTimeout(this.giveUpTimer);
    if (!this.pending) return;
    this.pending = null;
    this.busy(false);
    this.status("");
    this.pauseSuggest();
  },

  // A request sent before the drop is not answered by the new LiveView.
  reconnected() {
    this.giveUp();
  },

  changed(text) {
    this.textarea.value = text;
    if (!this.pending) this.status("");
    this.pauseSuggest();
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
    clearTimeout(this.pauseTimer);
    clearTimeout(this.giveUpTimer);
    document.removeEventListener("click", this.onSuggestClick);
    this.textarea.removeEventListener("input", this.onInput);
    this.el.removeEventListener("code-editor:find", this.onFind);
    if (this.themeObserver) this.themeObserver.disconnect();
    if (this.editor) this.editor.destroy();
    this.editor = null;
  },
};
