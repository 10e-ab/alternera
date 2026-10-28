// A Range select naming an earlier window as fully as it has room for. The
// server sends every way to name it, longest first, on the option
// (`data-labels`, see `AlterneraProxyWeb.Periods.labels/3`) — "Week 40 · 28 Sep –
// 4 Oct", then "28 Sep – 4 Oct" — and this shows the longest that fits, again
// whenever the window is resized. Which one fits depends on the screen.
//
// The select's own width is what is measured: a native select clips its text
// without an ellipsis, so a name that does not fit simply loses its end.
// The browser's own arrow, which sits inside the padding-right we leave it.
const ARROW_ROOM = 20;

const FitPeriodLabel = {
  mounted() {
    this.onResize = () => this.fit();
    window.addEventListener("resize", this.onResize);
    this.fit();
  },

  updated() {
    this.fit();
  },

  destroyed() {
    window.removeEventListener("resize", this.onResize);
  },

  fit() {
    const option = this.el.querySelector("option[data-labels]");
    if (!option) return;

    let labels;
    try {
      labels = JSON.parse(option.dataset.labels);
    } catch (_error) {
      return;
    }
    if (!labels.length) return;

    const style = getComputedStyle(this.el);
    const room =
      this.el.clientWidth -
      parseFloat(style.paddingLeft) -
      parseFloat(style.paddingRight) -
      ARROW_ROOM;

    this.canvas ||= document.createElement("canvas");
    const context = this.canvas.getContext("2d");
    context.font = style.font;

    option.textContent =
      labels.find((label) => context.measureText(label).width <= room) ||
      labels[labels.length - 1];
  },
};

export default FitPeriodLabel;
