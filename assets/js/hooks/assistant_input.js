// The assistant sidebar's message box (spec 057): Enter sends, Shift+Enter
// starts a new line, the convention of chat panels.
//
// An Enter that confirms an input-method composition (Japanese, Chinese,
// Korean input) only ends the composition: `isComposing`, and keyCode 229
// for the browsers that report the confirming keydown after compositionend.
// An empty or blank message is not sent. The form's own submit handler
// (phx-submit) does the rest, as the Send button does.
//
// The textarea is `phx-update="ignore"`, so this hook owns its value. What
// is typed is kept in sessionStorage as it changes and put back on mount:
// the sidebar is rendered by each page's LiveView, so moving to another
// page (or a reconnect) mounts a new, empty box. `assistant:sent` (the
// message was sent or queued) clears both. A message that was refused
// (an error) stays in the box. `assistant:edit` puts the queued message,
// taken out of the queue, back in the box before what is typed there: it
// was written first.
//
// Attachments: a file pasted into the box (a screenshot, a file copied in
// a file manager; `pastedFiles` tells them from a paste of text), dropped
// on the form or picked with its attach button ([data-attach]) is scaled
// down when it is a large picture (`scaled`) and uploaded to the sidebar
// component's `assistant_attachments` upload, which shows it above the box
// and checks it as it arrives. Only what is pasted, dropped or picked goes
// through here, so a picked picture is scaled as a pasted one is. A message
// of attachments alone may be sent. A queued message taken back to edit
// keeps its attachments on the server, shown in the same strip; the
// `assistant:edit` event carries its text alone. Attachments are not kept
// in the draft: a page change leaves them behind.
//
// History (`assistant_history.js`): Up with the caret on the box's first
// line shows the message sent before, Down on its last line the one after,
// back to what was typed; the caret goes to the start after Up and to the
// end after Down, so a long message is walked through as one step. The
// first Up asks the sidebar component for the user's sent messages
// (`history`, with a reply). Any modifier key leaves the arrow alone.
//
// Suggestion: `assistant:suggestion` carries the message the user would
// likely send next (or null), shown as the empty box's placeholder; Tab in
// the empty box puts it in, to send or edit. Shift+Tab and Tab in a box
// with text keep moving the focus.
//
// The box grows with its text, from its CSS min-height up to its
// max-height (40% of the window), and scrolls past that: refitted when a
// draft is put back, as it is typed in, and when a send empties it.

import { pastedFiles, pastedName, scaled } from "../assistant_attachments.js";
import { createHistory, onFirstLine, onLastLine } from "../assistant_history.js";

const DRAFT_KEY = "alterneraProxy.assistantDraft";
const UPLOAD = "assistant_attachments";

// Also ask_assistant.js's: a page's Ask the assistant puts its question in
// the draft before it opens the sidebar, and this hook puts it in the box.
export const readDraft = () => {
  try {
    return sessionStorage.getItem(DRAFT_KEY) || "";
  } catch (_error) {
    return "";
  }
};

export const writeDraft = (text) => {
  try {
    if (text === "") sessionStorage.removeItem(DRAFT_KEY);
    else sessionStorage.setItem(DRAFT_KEY, text);
  } catch (_error) {
    // Storage blocked (private mode, quota): the draft lives in the box only.
  }
};

export default {
  mounted() {
    // Measuring the box forces the browser to lay the page out, and a page
    // behind the sidebar can be large (a monitor table, a pipeline flow):
    // done on every keystroke, that made typing lag. So it runs at most once
    // a frame, and the collapse-and-measure only when the box may need to
    // shrink: the text did not grow (a deletion, or a paste over a selection
    // of the same length), or it lost a line break. Typing that adds text
    // only grows the box, which `scrollHeight > clientHeight` tells without
    // collapsing it first.
    const lineBreaks = (text) => text.split("\n").length - 1;
    this.lastLength = 0;
    this.lastBreaks = 0;
    this.frame = null;
    this.fit = () => {
      const el = this.el;
      const length = el.value.length;
      const breaks = lineBreaks(el.value);
      const mayShrink = length <= this.lastLength || breaks < this.lastBreaks;
      this.lastLength = length;
      this.lastBreaks = breaks;
      if (mayShrink) el.style.height = "auto";
      if (mayShrink || el.scrollHeight > el.clientHeight) {
        el.style.height = `${el.scrollHeight + 2}px`;
      }
    };
    this.scheduleFit = () => {
      if (this.frame !== null) return;
      this.frame = requestAnimationFrame(() => {
        this.frame = null;
        this.fit();
      });
    };

    const draft = readDraft();
    if (draft !== "" && this.el.value === "") this.el.value = draft;
    this.fit();

    this.history = createHistory();
    this.historyLoading = false;
    this.placeholder = this.el.getAttribute("placeholder") || "";
    this.suggestion = null;

    // Puts `text` in the box, the caret at its start or end.
    this.show = (text, caret) => {
      this.el.value = text;
      writeDraft(text);
      this.fit();
      const at = caret === "start" ? 0 : text.length;
      this.el.setSelectionRange(at, at);
    };

    this.historyUp = () => {
      const older = this.history.older(this.el.value);
      if (older !== null) this.show(older, "start");
    };

    this.onKeydown = (event) => {
      if (this.onHistoryKey(event) || this.onSuggestionKey(event)) return;
      if (event.key !== "Enter") return;
      if (event.shiftKey || event.altKey || event.ctrlKey || event.metaKey) return;
      if (event.isComposing || event.keyCode === 229) return;

      event.preventDefault();
      if (this.el.value.trim() === "" && !this.hasAttachments()) return;

      const form = this.el.form;
      if (form) form.requestSubmit();
    };

    this.onHistoryKey = (event) => {
      if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return false;
      if (event.shiftKey || event.altKey || event.ctrlKey || event.metaKey) return false;
      if (event.isComposing) return false;

      if (event.key === "ArrowUp") {
        if (!onFirstLine(this.el)) return false;
        if (this.history.loaded()) {
          if (this.history.entries.length === 0) return false;
          event.preventDefault();
          this.historyUp();
          return true;
        }
        event.preventDefault();
        if (this.historyLoading) return true;
        this.historyLoading = true;
        this.pushEventTo(this.el, "history", {}, (reply) => {
          this.historyLoading = false;
          this.history.load((reply && reply.entries) || []);
          this.historyUp();
        });
        return true;
      }

      if (!this.history.browsing() || !onLastLine(this.el)) return false;
      event.preventDefault();
      this.show(this.history.newer(), "end");
      return true;
    };

    this.onSuggestionKey = (event) => {
      if (event.key !== "Tab" || event.shiftKey || event.altKey || event.ctrlKey || event.metaKey)
        return false;
      if (!this.suggestion || this.el.value !== "") return false;
      event.preventDefault();
      this.show(this.suggestion, "end");
      return true;
    };

    this.onInput = () => {
      writeDraft(this.el.value);
      this.scheduleFit();
    };

    this.hasAttachments = () =>
      Boolean(this.el.form && this.el.form.querySelector("[data-attachment-entry]"));

    this.attach = async (files) => {
      if (files.length === 0) return;
      const ready = await Promise.all(files.map((file) => scaled(file)));
      this.upload(UPLOAD, ready);
    };

    this.onPaste = (event) => {
      const files = pastedFiles(event.clipboardData);
      if (files.length === 0) return;

      event.preventDefault();
      const now = new Date();
      this.attach(
        files.map((file) => {
          const name = pastedName(file, now);
          return name === file.name ? file : new File([file], name, { type: file.type });
        }),
      );
    };

    // The text the form sent, kept at submit: what is typed while the send
    // is on its way is not part of it.
    this.submitted = null;
    this.onSubmit = () => {
      this.submitted = this.el.value;
    };

    // Dropping files anywhere on the form; the ring says it takes them.
    const form = this.el.form;
    this.form = form;
    const carriesFiles = (event) =>
      Boolean(event.dataTransfer && Array.from(event.dataTransfer.types || []).includes("Files"));
    this.onDragOver = (event) => {
      if (!carriesFiles(event)) return;
      event.preventDefault();
      form.classList.add("ring-2", "ring-blue-400", "rounded-md");
    };
    this.onDragLeave = (event) => {
      if (event.relatedTarget && form.contains(event.relatedTarget)) return;
      form.classList.remove("ring-2", "ring-blue-400", "rounded-md");
    };
    this.onDrop = (event) => {
      if (!carriesFiles(event)) return;
      event.preventDefault();
      form.classList.remove("ring-2", "ring-blue-400", "rounded-md");
      this.attach(Array.from(event.dataTransfer.files || []));
    };

    // The attach button opens a picker of the hook's own, outside every
    // form, so what is picked goes through `attach` like a paste.
    this.onAttachClick = (event) => {
      if (!event.target.closest("[data-attach]")) return;
      const picker = document.createElement("input");
      picker.type = "file";
      picker.multiple = true;
      picker.addEventListener("change", () => this.attach(Array.from(picker.files || [])));
      picker.click();
    };

    this.el.addEventListener("keydown", this.onKeydown);
    this.el.addEventListener("input", this.onInput);
    this.el.addEventListener("paste", this.onPaste);
    if (form) {
      form.addEventListener("dragover", this.onDragOver);
      form.addEventListener("dragleave", this.onDragLeave);
      form.addEventListener("drop", this.onDrop);
      form.addEventListener("click", this.onAttachClick);
      form.addEventListener("submit", this.onSubmit, true);
    }

    this.handleEvent("assistant:sent", () => {
      this.history.record(this.submitted ?? this.el.value);
      this.submitted = null;
      this.el.value = "";
      writeDraft("");
      this.fit();
    });

    this.handleEvent("assistant:suggestion", ({ text }) => {
      this.suggestion = text || null;
      this.el.setAttribute("placeholder", this.suggestion || this.placeholder);
    });

    this.handleEvent("assistant:edit", ({ text }) => {
      const after = this.el.value.replace(/^\s+/, "");
      // A queued message of attachments alone has no text to put first.
      this.el.value = [text, after].filter((part) => part !== "").join("\n\n");
      writeDraft(this.el.value);
      this.fit();
      this.el.focus();
      this.el.setSelectionRange(text.length, text.length);
    });
  },

  destroyed() {
    if (this.frame !== null) cancelAnimationFrame(this.frame);
    this.el.removeEventListener("keydown", this.onKeydown);
    this.el.removeEventListener("input", this.onInput);
    this.el.removeEventListener("paste", this.onPaste);
    const form = this.form;
    if (form) {
      form.removeEventListener("dragover", this.onDragOver);
      form.removeEventListener("dragleave", this.onDragLeave);
      form.removeEventListener("drop", this.onDrop);
      form.removeEventListener("click", this.onAttachClick);
      form.removeEventListener("submit", this.onSubmit, true);
    }
  },
};
