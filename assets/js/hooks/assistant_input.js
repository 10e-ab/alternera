// The assistant sidebar's message box (spec 057): Enter sends, Shift+Enter
// starts a new line, the convention of chat panels.
//
// An Enter that confirms an input-method composition (Japanese, Chinese,
// Korean input) only ends the composition: `isComposing`, and keyCode 229
// for the browsers that report the confirming keydown after compositionend.
// An empty or blank message is not sent. The form's own submit handler
// (phx-submit) does the rest, as the Send button does.

export default {
  mounted() {
    this.onKeydown = (event) => {
      if (event.key !== "Enter") return;
      if (event.shiftKey || event.altKey || event.ctrlKey || event.metaKey) return;
      if (event.isComposing || event.keyCode === 229) return;

      event.preventDefault();
      if (this.el.value.trim() === "") return;

      const form = this.el.form;
      if (form) form.requestSubmit();
    };

    this.el.addEventListener("keydown", this.onKeydown);
  },

  destroyed() {
    this.el.removeEventListener("keydown", this.onKeydown);
  },
};
