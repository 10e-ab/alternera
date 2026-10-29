// PipelineText: the flow's Text layout (PipelinesLive.Editor.TextMode), a
// pipeline as YAML in a CodeMirror editor (the lua_editor.js bundle,
// `language: "pipeline_yaml"`, loaded as the LuaEditor hook loads it).
//
// The hook's element is phx-update="ignore": the server renders the text
// once, into the <textarea>, which stays as the editor until the bundle has
// loaded (or if it fails to) and is then hidden. After that:
//   browser → server: the text, 400 ms after the last change, as
//     "pipeline_text_change" {text} to the editor component;
//   server → browser: "pipeline_text:diagnostics" {id, diagnostics} marks
//     the lines the text's errors and warnings are on (the server's answer
//     to a change), and "pipeline_text:set" {id, text} replaces the text
//     (another member of the draft changed it); "pipeline_text:schema"
//     {id, schema} brings what completion and hover offer, asked for once
//     with "pipeline_text_schema" when the editor opens. A replacement that arrives
//     while a change of ours waits to go out is dropped: ours goes out and
//     wins, as a change on the cards does.
// data-read-only on the element (patched: only its children are ignored)
// makes the editor read only.

import { loadEditor } from "./lua_editor";

const DEBOUNCE_MS = 400;

function isDark() {
  return document.documentElement.getAttribute("data-theme") === "dark";
}

export default {
  mounted() {
    this.textarea = this.el.querySelector("textarea");
    this.timer = null;

    this.handleEvent("pipeline_text:diagnostics", ({ id, diagnostics }) => {
      if (id !== this.el.id || !this.editor) return;
      this.editor.setDiagnosticsList(diagnostics);
    });

    this.handleEvent("pipeline_text:schema", ({ id, schema }) => {
      if (id !== this.el.id) return;
      this.schema = schema;
      if (this.editor) this.editor.setSchema(schema);
    });

    this.handleEvent("pipeline_text:set", ({ id, text }) => {
      if (id !== this.el.id || this.timer) return;
      this.textarea.value = text;
      if (this.editor) this.editor.setDoc(text);
    });

    this.onInput = () => this.changed(this.textarea.value);
    this.textarea.addEventListener("input", this.onInput);

    loadEditor(this.el.dataset.editorSrc)
      .then((lib) => this.open(lib))
      .catch((err) => console.error("PipelineText:", err));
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
      language: "pipeline_yaml",
      schema: this.schema,
      onChange: (doc) => this.changed(doc),
    });

    if (!this.schema) this.pushEventTo(this.el, "pipeline_text_schema", {});

    this.textarea.hidden = true;

    this.themeObserver = new MutationObserver(() => this.editor.setDark(isDark()));
    this.themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });
  },

  readOnly() {
    return this.el.dataset.readOnly === "true";
  },

  changed(text) {
    this.textarea.value = text;
    clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.timer = null;
      this.pushEventTo(this.el, "pipeline_text_change", { text: this.textarea.value });
    }, DEBOUNCE_MS);
  },

  updated() {
    if (this.editor) this.editor.setReadOnly(this.readOnly());
  },

  destroyed() {
    this.gone = true;
    clearTimeout(this.timer);
    this.textarea.removeEventListener("input", this.onInput);
    if (this.themeObserver) this.themeObserver.disconnect();
    if (this.editor) this.editor.destroy();
    this.editor = null;
  },
};
