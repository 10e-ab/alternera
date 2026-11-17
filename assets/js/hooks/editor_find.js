// EditorFind: the find box over a code editor (`<.editor_find>`), as the
// payload find box of the log monitor: type to mark every match, Enter /
// Shift+Enter step through them, Escape or the × clears the box. The count
// reads "current/total", red when nothing matches.
//
// The box talks to the editor through its textarea (data-target-id, the
// LuaEditor hook, which needs data-find="true"): "code-editor:find" {term,
// index} out, "code-editor:found" {total, index} back, after a find and on
// every edit while a term is set. Ctrl/Cmd+F in the editor comes as
// "code-editor:find-key" {selected}: the box takes the focus, and the
// selected text, when there is one, as its term. "code-editor:ready" comes
// when an editor is (re)built: the box's term is found in it again.
// The element is looked up by its id each time and the answers are heard at
// the document, so an editor whose element was replaced is still the one
// the box finds in. Client-side only; nothing goes to the server.
export default {
  mounted() {
    this.input = this.el.querySelector("input");
    this.count = this.el.querySelector("[data-find-count]");
    this.clear = this.el.querySelector("[data-find-clear]");
    this.targetId = this.el.dataset.targetId;
    this.total = 0;
    this.index = 0;

    // The box may stand in the editor's form: its typing is not a change
    // of the form's (LiveView hears input and change at the document).
    this.input.addEventListener("input", (e) => {
      e.stopPropagation();
      this.find(0);
    });
    this.input.addEventListener("change", (e) => e.stopPropagation());

    this.input.addEventListener("keydown", (e) => {
      if (e.key === "Enter") {
        e.preventDefault();
        if (this.total) this.find((this.index + (e.shiftKey ? -1 : 1) + this.total) % this.total);
      } else if (e.key === "Escape" && this.input.value) {
        // The Workbench and dialogs close on an Escape that reaches the
        // window; one that clears the box goes no further.
        e.preventDefault();
        e.stopPropagation();
        this.reset();
      }
    });

    this.clear.addEventListener("click", () => {
      this.reset();
      this.input.focus();
    });

    // Only what the box's own editor sends.
    const mine = (event) => event.target && event.target.id === this.targetId;

    this.onFound = (event) => {
      if (!mine(event)) return;
      const { total, index } = event.detail || {};
      this.total = total || 0;
      this.index = index || 0;
      this.render();
    };

    this.onFindKey = (event) => {
      if (!mine(event)) return;
      const selected = (event.detail && event.detail.selected) || "";
      if (selected) {
        this.input.value = selected;
        this.find(0);
      }
      this.input.focus();
      this.input.select();
    };

    // A rebuilt editor starts with no term: the box's is found in it again.
    this.onReady = (event) => {
      if (mine(event) && this.input.value) this.find(this.index);
    };

    document.addEventListener("code-editor:found", this.onFound);
    document.addEventListener("code-editor:find-key", this.onFindKey);
    document.addEventListener("code-editor:ready", this.onReady);
    this.render();
  },

  destroyed() {
    document.removeEventListener("code-editor:found", this.onFound);
    document.removeEventListener("code-editor:find-key", this.onFindKey);
    document.removeEventListener("code-editor:ready", this.onReady);
  },

  find(index) {
    const target = document.getElementById(this.targetId);
    if (!target) return;
    target.dispatchEvent(
      new CustomEvent("code-editor:find", { detail: { term: this.input.value, index } }),
    );
  },

  reset() {
    this.input.value = "";
    this.find(0);
  },

  render() {
    const term = this.input.value;
    this.count.textContent = term ? `${this.total ? this.index + 1 : 0}/${this.total}` : "";
    this.count.classList.toggle("text-red-600", !!term && !this.total);
    this.count.classList.toggle("dark:text-red-400", !!term && !this.total);
    this.clear.hidden = !term;
  },
};
