// The next step in the top bar (RequestLive.NextStep.bar): shown while the
// card named by `data-card` has scrolled up behind the bar. The card is looked
// up each time: a render may take it away or draw another. `data-on` is
// written here only, so it is put back after each render.
export const NextStepBar = {
  mounted() {
    this.check = () => {
      if (this.frame) return;
      this.frame = requestAnimationFrame(() => {
        this.frame = null;
        this.show();
      });
    };
    window.addEventListener("scroll", this.check, { passive: true });
    window.addEventListener("resize", this.check);
    this.show();
  },

  updated() {
    this.show();
  },

  destroyed() {
    if (this.frame) cancelAnimationFrame(this.frame);
    window.removeEventListener("scroll", this.check);
    window.removeEventListener("resize", this.check);
  },

  show() {
    const card = document.getElementById(this.el.dataset.card);
    const bar = document.getElementById("page-bar");
    const past = card && bar && card.getBoundingClientRect().bottom <= bar.getBoundingClientRect().bottom;
    this.el.toggleAttribute("data-on", !!past);
  },
};
