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
// (an error, a full queue) stays in the box.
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
    this.fit = () => {
      this.el.style.height = "auto";
      this.el.style.height = `${this.el.scrollHeight + 2}px`;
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
      this.fit();
    };

    this.el.addEventListener("keydown", this.onKeydown);
    this.el.addEventListener("input", this.onInput);

    this.handleEvent("assistant:sent", () => {
      this.el.value = "";
      writeDraft("");
      this.fit();
    });
  },

  destroyed() {
    this.el.removeEventListener("keydown", this.onKeydown);
    this.el.removeEventListener("input", this.onInput);
  },
};
