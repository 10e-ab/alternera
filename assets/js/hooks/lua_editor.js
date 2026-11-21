// LuaEditor: a CodeMirror 6 editor over the Script step's source textarea
// (PipelinesLive.Plugins.ScriptEditor).
//
// The hook sits on the <textarea> itself, which stays the form's field and
// the single source of truth: its phx-change/phx-debounce, LiveView's form
// recovery and the CopyContent button keep reading it. The editor is drawn
// into the sibling element named by data-editor-parent (phx-update="ignore",
// so patches leave CodeMirror's DOM alone). CodeMirror lives in a separate
// bundle (assets/js/lua_editor.js, URL in data-editor-src), injected once per
// page load as a classic <script> from our own origin, which the CSP's
// script-src 'self' allows without a nonce. Until it has loaded (or if it
// fails to) the textarea stays visible and works as before.
//
// Sync model:
//   editor → textarea: every change the user makes is written into
//     textarea.value and an `input` event is dispatched on it, so the
//     textarea's own phx-change and 500 ms debounce run as if it was typed.
//   server → editor: a source the server replaces (Generate from step
//     input, the starter swapped on a direction change) arrives as the
//     push_event "lua_editor:set" {id, source} and always wins. Otherwise,
//     when a patch leaves the textarea with a value other than the
//     editor's, the editor takes it only while it is not focused and has
//     no edit the server has not echoed yet; else the textarea is put back
//     to the editor's text (a stale echo of an older debounced value must
//     not undo what was typed since). Remote changes are annotated in the
//     editor so they are not sent back.
// Because the hook is on the patched textarea, updated() runs on every
// patch and re-reads data-read-only, data-fields (the step input's JSON
// paths, names only) and data-error-line/data-error-message (the error
// marker), or, when the textarea has it, data-diagnostics (a JSON list of
// {line, message}, every line marked; a language step's check). The
// textarea's `hidden` attribute is set by the hook and kept out of
// patches with ignoreAttributes.
//
// Editing together (the EditingFocus hook on the pipeline form): the
// editor's caret goes out as the DOM event "editing:caret" {offset} on the
// textarea (bubbling), on every selection change while it has the focus,
// and {offset: null} when it loses it. The others' carets in this source
// come in as "editing:remote-carets" [{client_id, name, color, offset}] on
// the textarea (the latest also as textarea.editingRemoteCarets, for an
// editor that opens later) and are drawn by CodeMirror.
//
// The assistant's place (assets/js/assistant_place.js): the lines the
// selection covers go out as the DOM event "alternera:code-lines" {from,
// to} on the textarea (bubbling) when they change while it has the focus.
//
// A YAML text (a stored schema's, an API definition's document):
// data-paste-json names the event JSON pasted into the editor goes to, as
// {text}, at the LiveComponent (or LiveView) the textarea is in; its reply
// {yaml} is pasted in its place ({error} pastes the text as it is). The
// server's marks for the text (YAML that does not read) come as the
// push_event "lua_editor:diagnostics" {id, diagnostics}, [{line,
// severity, message}], and replace the ones shown. data-format-yaml names
// the event a Format button's text goes to, as {text}; its reply is {text}
// formatted, or {error} ("invalid", "changed", "too_large" or "failed"),
// each shown by the note data-format-error, data-format-changed,
// data-format-too-large or data-format-failed names.
//
// A find box beside it (data-find="true", the EditorFind hook): the box
// sends "code-editor:find" {term, index} to the textarea; the matches come
// back as "code-editor:found" {total, index} on it, after the find and on
// every edit while a term is set, and Ctrl/Cmd+F in the editor sends
// "code-editor:find-key" {selected} for the box to take the focus. Once the
// editor is up, "code-editor:ready": a box with a term finds it again in a
// rebuilt editor. These three bubble, so the box hears them at the document
// from whichever element has the id now.

let loader = null;

export function loadEditor(src) {
  if (window.AlterneraProxyLuaEditor) return Promise.resolve(window.AlterneraProxyLuaEditor);
  if (loader) return loader;

  loader = new Promise((resolve, reject) => {
    const script = document.createElement("script");
    script.src = src;
    script.onload = () => resolve(window.AlterneraProxyLuaEditor);
    script.onerror = () => {
      loader = null;
      reject(new Error(`failed to load ${src}`));
    };
    document.head.appendChild(script);
  });

  return loader;
}

function isDark() {
  return document.documentElement.getAttribute("data-theme") === "dark";
}

function parseFields(el) {
  try {
    // A list, or an object for an OpenAPI document ({dependencies, schemas}).
    const fields = JSON.parse(el.dataset.fields || "[]");
    return fields && typeof fields === "object" ? fields : [];
  } catch (err) {
    console.error("LuaEditor: data-fields is not JSON", err);
    return [];
  }
}

function parseDiagnostics(el) {
  try {
    const list = JSON.parse(el.dataset.diagnostics || "[]");
    return Array.isArray(list) ? list : [];
  } catch (err) {
    console.error("LuaEditor: data-diagnostics is not JSON", err);
    return [];
  }
}

export default {
  mounted() {
    this.dirty = false;
    this.handleEvent("lua_editor:set", ({ id, source }) => {
      if (id !== this.el.id) return;
      this.el.value = source;
      this.dirty = false;
      if (this.editor) this.editor.setDoc(source);
    });
    this.handleEvent("lua_editor:diagnostics", ({ id, diagnostics }) => {
      if (id !== this.el.id) return;
      this.diagnostics = Array.isArray(diagnostics) ? diagnostics : [];
      if (this.editor) this.editor.setDiagnosticsList(this.diagnostics);
    });

    loadEditor(this.el.dataset.editorSrc)
      .then((lib) => this.open(lib))
      .catch((err) => console.error("LuaEditor:", err));

    this.onRemoteCarets = (event) => {
      if (this.editor) this.editor.setRemoteCarets(Array.isArray(event.detail) ? event.detail : []);
    };
    this.el.addEventListener("editing:remote-carets", this.onRemoteCarets);

    // "code-editor:format" (a Format button's JS.dispatch to the textarea):
    // the source formatted in the editor, a JSON body template at once,
    // Lua by StyLua in a worker (data-format-worker-src). The textarea's
    // data-format-error names the element that says it does not parse,
    // data-format-failed the one that says the formatter could not run;
    // the next edit hides them again.
    this.onFormat = () => {
      if (!this.editor || !this.editor.format) return;
      Promise.resolve(this.editor.format()).then(
        (outcome) => this.showFormatNote(outcome),
        (err) => {
          console.error("LuaEditor: format failed", err);
          this.showFormatNote("failed");
        },
      );
    };
    this.el.addEventListener("code-editor:format", this.onFormat);

    this.onFind = (event) => {
      const { term, index } = event.detail || {};
      if (this.editor) this.editor.find(term, index);
    };
    this.el.addEventListener("code-editor:find", this.onFind);
  },

  emit(name, detail) {
    this.el.dispatchEvent(new CustomEvent(name, { bubbles: true, detail }));
  },

  // Pasted JSON as YAML, from the server (data-paste-json names the
  // event): the reply, or {error} when the push failed.
  convertJson(text) {
    return this.pushEventTo(this.el, this.el.dataset.pasteJson, { text }).then((results) => {
      const result = Array.isArray(results) ? results[0] : null;
      if (result && result.status === "fulfilled") return result.value.reply || {};
      console.error("LuaEditor: convert_json failed", result && result.reason);
      return { error: "no reply" };
    });
  },

  // The YAML formatted by the server (data-format-yaml names the event):
  // the reply, or {error: "failed"} when the push failed.
  formatYaml(text) {
    return this.pushEventTo(this.el, this.el.dataset.formatYaml, { text }).then((results) => {
      const result = Array.isArray(results) ? results[0] : null;
      if (result && result.status === "fulfilled") return result.value.reply || { error: "failed" };
      console.error("LuaEditor: format_yaml failed", result && result.reason);
      return { error: "failed" };
    });
  },

  // One note at most: "invalid", "changed", "too_large" or "failed" shows
  // its own, anything else hides them.
  showFormatNote(outcome) {
    this.toggleNote(this.el.dataset.formatError, outcome === "invalid");
    this.toggleNote(this.el.dataset.formatChanged, outcome === "changed");
    this.toggleNote(this.el.dataset.formatTooLarge, outcome === "too_large");
    this.toggleNote(this.el.dataset.formatFailed, outcome === "failed");
  },

  toggleNote(id, shown) {
    const note = id && document.getElementById(id);
    if (!note) return;
    // The template renders the note `hidden`; a patch arriving after the
    // format (the edit's own debounced change) must not hide it again.
    this.js().ignoreAttributes(note, ["hidden"]);
    note.hidden = !shown;
  },

  open(lib) {
    const parent = document.getElementById(this.el.dataset.editorParent);
    if (this.gone || !lib || !parent || this.editor) return;

    this.editor = lib.create({
      parent,
      doc: this.el.value,
      readOnly: this.el.dataset.readOnly === "true",
      fields: parseFields(this.el),
      isDark: isDark(),
      labelledBy: this.el.dataset.labelledBy,
      language: this.el.dataset.language || "lua",
      formatWorkerSrc: this.el.dataset.formatWorkerSrc,
      // data-fill="true": the editor takes its container's height.
      fill: this.el.dataset.fill === "true",
      pasteJson: this.el.dataset.pasteJson ? (text) => this.convertJson(text) : null,
      formatYaml: this.el.dataset.formatYaml ? (text) => this.formatYaml(text) : null,
      onFound: this.el.dataset.find === "true" ? (found) => this.emit("code-editor:found", found) : null,
      onFindKey:
        this.el.dataset.find === "true" ? (selected) => this.emit("code-editor:find-key", { selected }) : null,
      onChange: (doc) => {
        this.el.value = doc;
        this.dirty = true;
        this.showFormatNote(null);
        this.el.dispatchEvent(new Event("input", { bubbles: true }));
      },
      onCaret: (offset) => {
        this.el.dispatchEvent(new CustomEvent("editing:caret", { bubbles: true, detail: { offset } }));
      },
      onLines: (lines) => {
        this.el.dispatchEvent(new CustomEvent("alternera:code-lines", { bubbles: true, detail: lines }));
      },
    });

    if (Array.isArray(this.el.editingRemoteCarets)) this.editor.setRemoteCarets(this.el.editingRemoteCarets);

    this.js().ignoreAttributes(this.el, ["hidden"]);
    this.el.hidden = true;
    if (this.el.dataset.find === "true") this.emit("code-editor:ready", {});
    this.syncError();
    if (this.diagnostics) this.editor.setDiagnosticsList(this.diagnostics);

    this.themeObserver = new MutationObserver(() => this.editor.setDark(isDark()));
    this.themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });
  },

  updated() {
    if (!this.editor) return;

    const doc = this.editor.getDoc();
    if (this.el.value === doc) {
      this.dirty = false;
    } else if (!this.dirty && !this.editor.hasFocus()) {
      this.editor.setDoc(this.el.value);
    } else {
      this.el.value = doc;
    }

    this.editor.setReadOnly(this.el.dataset.readOnly === "true");
    this.editor.setFields(parseFields(this.el));
    this.syncError();
  },

  // The server's marks: data-diagnostics, a JSON list of {line, message}
  // (a language step's check, every line it names), or else the one
  // data-error-line/data-error-message marker. Read on every patch, so the
  // marks shown are always the ones the server last rendered.
  syncError() {
    if (this.el.dataset.diagnostics !== undefined) {
      this.editor.setDiagnosticsList(parseDiagnostics(this.el));
      return;
    }
    const line = parseInt(this.el.dataset.errorLine || "", 10);
    this.editor.setError(Number.isNaN(line) ? null : line, this.el.dataset.errorMessage || null);
  },

  destroyed() {
    this.gone = true;
    this.el.removeEventListener("editing:remote-carets", this.onRemoteCarets);
    this.el.removeEventListener("code-editor:format", this.onFormat);
    this.el.removeEventListener("code-editor:find", this.onFind);
    if (this.themeObserver) this.themeObserver.disconnect();
    if (this.editor) this.editor.destroy();
    this.editor = null;
    this.el.hidden = false;
  },
};
