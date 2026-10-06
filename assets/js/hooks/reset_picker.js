// ResetPicker: a select used as an "Add …" menu goes back to its first option
// (the "Add …" prompt) once its choice has been sent.
//
// The server cannot do it: LiveView never patches the value of the input that
// has focus, and the select still has focus right after the choice. The
// listener on the select itself runs before LiveView's delegated change
// handler, so the reset waits for the next tick, after the value was read.
const ResetPicker = {
  mounted() {
    this.reset = () => {
      setTimeout(() => {
        this.el.selectedIndex = 0;
      }, 0);
    };

    this.el.addEventListener("change", this.reset);
  },

  destroyed() {
    this.el.removeEventListener("change", this.reset);
  },
};

export default ResetPicker;
