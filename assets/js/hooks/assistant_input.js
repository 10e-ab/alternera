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
// The box grows with its text, from its CSS min-height up to its
// max-height (40% of the window), and scrolls past that: refitted when a
// draft is put back, as it is typed in, and when a send empties it.

const DRAFT_KEY = "alterneraProxy.assistantDraft";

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

    this.onKeydown = (event) => {
      if (event.key !== "Enter") return;
      if (event.shiftKey || event.altKey || event.ctrlKey || event.metaKey) return;
      if (event.isComposing || event.keyCode === 229) return;

      event.preventDefault();
      if (this.el.value.trim() === "") return;

      const form = this.el.form;
      if (form) form.requestSubmit();
    };

    this.onInput = () => {
      writeDraft(this.el.value);
      this.scheduleFit();
    };

    this.el.addEventListener("keydown", this.onKeydown);
    this.el.addEventListener("input", this.onInput);

    this.handleEvent("assistant:sent", () => {
      this.el.value = "";
      writeDraft("");
      this.fit();
    });

    this.handleEvent("assistant:edit", ({ text }) => {
      const after = this.el.value.replace(/^\s+/, "");
      this.el.value = after === "" ? text : `${text}\n\n${after}`;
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
  },
};
