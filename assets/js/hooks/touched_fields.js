// TouchedFields: tells the server (`data-event`) at the first keystroke in a
// field of the element's fieldset. Many of a test's fields (an assertion's
// value, a condition's, a header) reach the server only on blur, which would
// leave Save disabled while they are typed in, and a click on it lost. Told
// once per draft: `data-dirty` going back to false arms it again.
export default {
  mounted() {
    this.told = false;
    this.onInput = (event) => {
      if (this.told || !event.target.closest("fieldset")) return;
      if (event.target.name === "exchange_id") return;
      this.told = true;
      this.pushEventTo(this.el, this.el.dataset.event);
    };
    this.el.addEventListener("input", this.onInput);
  },

  updated() {
    if (this.el.dataset.dirty === "false") this.told = false;
  },

  destroyed() {
    this.el.removeEventListener("input", this.onInput);
  },
};
