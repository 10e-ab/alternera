// The assistant message box's history (AssistantInput): Up on the box's
// first line shows the message sent before the one shown, Down on its last
// line the one after, and Down past the newest puts back what was in the
// box when Up was first pressed, as a shell's history does.
//
// `entries` are newest first: what the server sent (`history`, the user's
// messages across their conversations) with what this page sent since in
// front. They load on the first Up (`load`), so a box nobody presses Up in
// costs no request. A recalled message may be edited before it is sent;
// the history keeps it as it was.

export const createHistory = () => ({
  entries: [],
  fetched: false,
  index: -1,
  draft: "",

  // Whether the server's history is in.
  loaded() {
    return this.fetched;
  },

  load(entries) {
    this.fetched = true;
    this.entries = dedupe([...this.entries, ...(entries || [])]);
  },

  browsing() {
    return this.index !== -1;
  },

  // The message before the one shown, or null at the oldest (or with none).
  older(current) {
    const entries = this.entries;
    if (this.index + 1 >= entries.length) return null;
    if (this.index === -1) this.draft = current;
    this.index += 1;
    return entries[this.index];
  },

  // The message after the one shown, the draft past the newest, or null
  // when not browsing.
  newer() {
    if (this.index === -1) return null;
    this.index -= 1;
    return this.index === -1 ? this.draft : this.entries[this.index];
  },

  // A message was sent: it is the newest, and browsing starts afresh.
  record(text) {
    this.index = -1;
    this.draft = "";
    if (text.trim() === "") return;
    this.entries = dedupe([text, ...this.entries]);
  },

  reset() {
    this.index = -1;
    this.draft = "";
  },
});

const dedupe = (entries) => {
  const seen = new Set();
  return entries.filter((entry) => {
    if (seen.has(entry)) return false;
    seen.add(entry);
    return true;
  });
};

// Whether Up should leave the text for the history: the caret, with
// nothing selected, is on the first line. Down: on the last line.
export const onFirstLine = (el) =>
  el.selectionStart === el.selectionEnd && !el.value.slice(0, el.selectionStart).includes("\n");

export const onLastLine = (el) =>
  el.selectionStart === el.selectionEnd && !el.value.slice(el.selectionEnd).includes("\n");
