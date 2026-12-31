// ProseEdit: a long text of the work module (a request's answer, a
// system's or person's texts, Solved before, a document), written in
// Markdown, shown rendered and edited in place
// (RecordPage.prose_section/1).
//
// The hook's element holds the server's rendering of the text (the
// element with data-prose-shown, or the dashed data-prose-start box when
// it is empty), its Markdown in data-markdown, and the editor
// (data-prose-editor, phx-update="ignore"): a toolbar, the place for
// CodeMirror (data-prose-cm), a plain textarea (data-prose-fallback), a
// foot of hints and the link popover (data-prose-linkpop).
//
// A click on the shown text (not on a link in it, not a drag that
// selected some), Enter on it, or a click on the empty box starts the
// editing: data-editing on the element, which the CSS turns into the
// editor in place of the text. CodeMirror comes from the editor bundle
// (lua_editor.js, data-editor-src, loaded once per page as LuaEditor
// loads it: a same-origin script the CSP allows); until it has loaded,
// or if it fails, the textarea is the editor and works the same way
// without the toolbar. data-editor="markdown" marks that CodeMirror is
// there.
//
// The editing ends when the focus leaves the editor: the text, trimmed
// (normalizeProse), is pushed as `data-event` (default "inline_save")
// with {field, value, ...data-value-*}, as InlineEdit does, when it
// changed. The server saves it, renders the new text in place and
// answers "record-saved" (the page's "Saved" mark); the foot's Done
// button does the same. Escape (outside the link popover) or Cancel ends
// it with the text put back; when the text changed, the foot asks first
// (Save, Discard, Keep editing; Escape there keeps editing). "record-refused" with
// this field puts the old text back. data-editing and data-editor are
// kept out of patches (ignoreAttributes); a patch while the editing is
// going on does not touch the text being written. When it brings another
// text (someone else saved one meanwhile), data-outside is set: the foot
// says so with Save mine, Discard mine and Keep editing, and the end of
// the focus no longer saves, since that would write over the other text
// unasked.
//
// A form field (RecordPage.prose_field/1 with `name`, a task's notes):
// the textarea carries the name and is what the form posts. Its own
// input and change events are held back while the editing goes on, and
// when it ends a changed text is written into it and one `input` event
// sent, so the form's phx-change runs once with it. Out of the editing
// the textarea holds the server's text, so a change to another field of
// the form posts it unchanged.
//
// A composer (prose_field/1 with `composer`, data-composer: the box a
// note, a question, a comment or a reply is written in): the editor is
// always there, nothing is shown rendered and nothing is saved on blur.
// CodeMirror replaces the textarea once the bundle has loaded and the box
// is on screen (a hidden reply box: when the textarea first takes the
// focus); every change of the text is written into the textarea with an
// `input` event, so the form's phx-change and its submit see it as they
// saw the textarea. Mod-Enter submits the form, Escape leaves the box.
// The server empties it after a send with push_event "prose-reset"
// {id, value}; a new data-placeholder is taken over in place.
import { loadEditor } from "./lua_editor";
import { changedOutside, inlinePayload, normalizeProse, startsEditing, popoverPlace } from "./prose_edit_state";

const POPOVER_WIDTH = 330;

export const ProseEdit = {
  mounted() {
    this.original = this.el.dataset.markdown || "";
    this.editing = false;
    this.js().ignoreAttributes(this.el, ["data-editing", "data-editor", "data-unsaved", "data-outside"]);

    this.container = this.el.querySelector("[data-prose-editor]");
    this.textarea = this.el.querySelector("[data-prose-fallback]");
    this.pop = this.el.querySelector("[data-prose-linkpop]");
    this.composer = this.el.hasAttribute("data-composer");
    this.formField = this.textarea.hasAttribute("name") && !this.composer;
    if (this.formField) {
      this.textarea.value = this.original;
      this.holdBack = (event) => {
        if (!this.sending) event.stopPropagation();
      };
      this.textarea.addEventListener("input", this.holdBack);
      this.textarea.addEventListener("change", this.holdBack);
    }

    this.onClick = (event) => {
      if (this.editing || this.composer) return;
      if (event.target.closest("[data-prose-start]")) {
        this.start();
        return;
      }
      const shown = event.target.closest("[data-prose-shown]");
      if (!shown) return;
      const selection = window.getSelection();
      const selectedText =
        selection && !selection.isCollapsed && shown.contains(selection.anchorNode) ? selection.toString() : "";
      if (startsEditing({ onLink: !!event.target.closest("a[href]"), selectedText })) this.start();
    };
    this.el.addEventListener("click", this.onClick);

    this.onKeydown = (event) => {
      if (this.editing || this.composer || event.target.closest("a[href]")) return;
      if (event.target.matches("[data-prose-shown]") && (event.key === "Enter" || event.key === " ")) {
        event.preventDefault();
        this.start();
      }
    };
    this.el.addEventListener("keydown", this.onKeydown);

    // A click on the editor's own chrome (the toolbar's gaps, the foot)
    // keeps the focus where it is, so it does not end the editing.
    this.container.addEventListener("mousedown", (event) => {
      if (!event.target.closest(".cm-editor, input, textarea, a, button")) event.preventDefault();
    });
    // The toolbar's buttons act on the editor without taking the focus.
    this.container.addEventListener("mousedown", (event) => {
      if (event.target.closest("[data-md]")) event.preventDefault();
    });
    // Done saves, as a click away does. Cancel, as Escape, leaves: at
    // once when nothing changed, else after asking (`leave/0`): Save,
    // Discard or Keep editing.
    this.container.addEventListener("click", (event) => {
      if (!this.editing) return;
      if (event.target.closest("[data-prose-done]")) this.finish(true);
      else if (event.target.closest("[data-prose-cancel]")) this.leave();
      else if (event.target.closest("[data-prose-discard]")) this.finish(false);
      else if (event.target.closest("[data-prose-keep]")) this.keepEditing();
    });
    this.container.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && event.target.closest("[data-prose-unsaved]")) {
        event.preventDefault();
        event.stopPropagation();
        this.keepEditing();
      }
    });
    this.container.addEventListener("click", (event) => {
      const button = event.target.closest("[data-md]");
      if (!button || !this.editor) return;
      if (button.dataset.md === "link") this.openLink();
      else this.editor.run(button.dataset.md);
    });

    this.container.addEventListener("focusout", (event) => {
      if (!this.editing) return;
      if (event.relatedTarget && this.container.contains(event.relatedTarget)) return;
      if (this.el.hasAttribute("data-outside")) return this.leaveOutside();
      this.finish(true);
    });

    this.textarea.addEventListener("keydown", (event) => {
      if (this.composer) {
        if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
          event.preventDefault();
          this.submit();
        }
        return;
      }
      if (event.key === "Escape") {
        event.preventDefault();
        this.leave();
      }
    });

    if (this.composer) {
      this.textarea.addEventListener("focusin", () => {
        if (!this.editor && this.lib) this.openComposer(true);
      });
      // JS.dispatch("prose:focus") (a reply box that has just been shown):
      // JS.show lays the box out on a later frame, and a box that is not
      // laid out takes no focus, so the focus waits for two frames.
      this.el.addEventListener("prose:focus", () => {
        requestAnimationFrame(() =>
          requestAnimationFrame(() => {
            if (this.gone) return;
            if (this.editor) this.editor.focus(true);
            else if (this.lib) this.openComposer(true);
            else this.textarea.focus();
          }),
        );
      });
      this.handleEvent("prose-reset", ({ id, value, focus }) => {
        if (id !== this.el.id) return;
        this.setText(value || "");
        if (!focus) return;
        this.el.scrollIntoView({ block: "center" });
        this.el.dispatchEvent(new CustomEvent("prose:focus"));
      });
    }

    this.setupLinkPopover();

    this.handleEvent("record-refused", ({ field, value, id }) => {
      if (field !== this.el.dataset.field) return;
      if (id && this.el.dataset.valueId && this.el.dataset.valueId !== String(id)) return;
      this.original = value || "";
      if (this.editing) this.setText(this.original);
    });

    loadEditor(this.el.dataset.editorSrc)
      .then((lib) => {
        this.lib = lib;
        if (this.composer && !this.gone && this.el.offsetParent !== null) this.openComposer(false);
      })
      .catch((err) => console.error("ProseEdit: the editor did not load, the plain text box is used", err));
  },

  updated() {
    if (this.composer) {
      const placeholder = this.el.dataset.placeholder || "";
      if (placeholder !== this.textarea.placeholder) {
        this.textarea.placeholder = placeholder;
        if (this.editor) this.editor.setPlaceholder(placeholder);
      }
      return;
    }
    const now = this.el.dataset.markdown || "";
    if (this.editing) {
      if (!changedOutside(this.original, now)) return;
      this.original = now;
      // The two came to the same text: nothing to ask about.
      this.el.toggleAttribute("data-outside", normalizeProse(this.text()) !== normalizeProse(now));
      return;
    }
    this.original = now;
    if (this.formField) this.textarea.value = this.original;
  },

  destroyed() {
    this.gone = true;
    if (this.editor) this.editor.destroy();
    this.editor = null;
  },

  // CodeMirror once the bundle is there, made the first time it is needed.
  markdownEditor() {
    if (this.editor || !this.lib || !this.lib.createMarkdown) return this.editor;
    const parent = this.el.querySelector("[data-prose-cm]");
    this.editor = this.lib.createMarkdown({
      parent,
      doc: this.composer ? this.textarea.value : this.original,
      label: this.el.getAttribute("aria-label") || this.el.dataset.field,
      placeholder: this.el.dataset.placeholder,
      onEscape: () => (this.composer ? this.editor && this.editor.view.contentDOM.blur() : this.leave()),
      onChange: this.composer ? (text) => this.changed(text) : null,
      onSubmit: this.composer ? () => this.submit() : null,
      onLink: () => this.openLink(),
      onFormats: (formats) => {
        this.container.querySelectorAll("[data-md]").forEach((button) => {
          button.setAttribute("aria-pressed", String(formats.has(button.dataset.md)));
        });
      },
    });
    this.el.setAttribute("data-editor", "markdown");
    return this.editor;
  },

  // A composer's CodeMirror, in place of its textarea.
  openComposer(focus) {
    const hadFocus = document.activeElement === this.textarea;
    const editor = this.markdownEditor();
    if (editor && (focus || hadFocus)) editor.focus(true);
  },

  // A composer's text changed: the textarea follows, and the form hears it.
  changed(text) {
    this.textarea.value = text;
    this.textarea.dispatchEvent(new Event("input", { bubbles: true }));
  },

  submit() {
    const form = this.textarea.form;
    if (form) form.requestSubmit();
  },

  start() {
    if (this.editing || this.gone) return;
    this.editing = true;
    this.started = this.original;
    this.el.setAttribute("data-editing", "");
    const editor = this.markdownEditor();
    if (editor) {
      editor.setDoc(this.original);
      editor.focus(true);
    } else {
      this.textarea.value = this.original;
      this.textarea.focus();
      this.textarea.setSelectionRange(this.textarea.value.length, this.textarea.value.length);
    }
  },

  text() {
    return this.el.getAttribute("data-editor") === "markdown" && this.editor ? this.editor.getDoc() : this.textarea.value;
  },

  setText(text) {
    if (this.editor) this.editor.setDoc(text);
    this.textarea.value = text;
  },

  // Escape or Cancel: an unchanged text closes at once; a changed one
  // asks first, in the editor's foot, with Save in focus.
  leave() {
    if (!this.editing) return;
    if (normalizeProse(this.text()) === this.started) return this.finish(false);
    this.el.setAttribute("data-unsaved", "");
    const save = this.container.querySelector("[data-prose-unsaved] [data-prose-done]");
    if (save) save.focus();
  },

  // The focus went elsewhere while the text was changed by someone else: an
  // untouched text gives way to theirs, a changed one waits for an answer.
  leaveOutside() {
    if (normalizeProse(this.text()) === this.started) this.finish(false);
    else this.el.setAttribute("data-unsaved", "");
  },

  keepEditing() {
    this.el.removeAttribute("data-unsaved");
    if (this.editor && this.el.getAttribute("data-editor") === "markdown") this.editor.focus(false);
    else this.textarea.focus();
  },

  // Ends the editing; with `save`, a changed text goes to the server.
  finish(save) {
    if (!this.editing) return;
    const value = normalizeProse(this.text());
    this.editing = false;
    this.el.removeAttribute("data-unsaved");
    this.el.removeAttribute("data-outside");
    this.closeLink(false);
    this.el.removeAttribute("data-editing");
    if (document.activeElement && this.container.contains(document.activeElement)) document.activeElement.blur();
    if (this.formField) this.textarea.value = save ? value : this.original;
    if (!save || value === this.original) return;
    this.original = value;
    if (this.formField) {
      this.sending = true;
      try {
        this.textarea.dispatchEvent(new Event("input", { bubbles: true }));
      } finally {
        this.sending = false;
      }
    } else {
      this.pushEvent(this.el.dataset.event || "inline_save", inlinePayload(this.el.dataset, value));
    }
  },

  // The link popover (Mod-K, the toolbar's link button): the link the
  // caret is in, or the selected text, with its address; Enter or "Add
  // link" writes it, Escape or Cancel goes back to the text.
  setupLinkPopover() {
    if (!this.pop) return;
    this.linkText = this.pop.querySelector("[data-link-text]");
    this.linkUrl = this.pop.querySelector("[data-link-url]");
    this.pop.addEventListener("keydown", (event) => {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        this.closeLink(true);
      } else if (event.key === "Enter") {
        event.preventDefault();
        this.applyLink();
      }
    });
    this.pop.addEventListener("click", (event) => {
      const action = event.target.closest("[data-link-action]");
      if (!action) return;
      if (action.dataset.linkAction === "apply") this.applyLink();
      else this.closeLink(true);
    });
  },

  openLink() {
    if (!this.editor || !this.pop) return;
    this.linkRange = this.editor.linkTarget();
    this.linkText.value = this.linkRange.text;
    this.linkUrl.value = this.linkRange.url;
    const place = popoverPlace(this.editor.caretCoords(), this.container.getBoundingClientRect(), POPOVER_WIDTH);
    this.pop.style.top = `${place.top}px`;
    this.pop.style.left = `${place.left}px`;
    this.pop.hidden = false;
    (this.linkRange.text ? this.linkUrl : this.linkText).focus();
  },

  applyLink() {
    if (!this.linkRange || !this.editor) return;
    this.editor.applyLink(this.linkRange, this.linkText.value, this.linkUrl.value);
    this.closeLink(false);
  },

  closeLink(refocus) {
    if (!this.pop || this.pop.hidden) return;
    this.pop.hidden = true;
    this.linkRange = null;
    if (refocus && this.editor) this.editor.focus(false);
  },
};
