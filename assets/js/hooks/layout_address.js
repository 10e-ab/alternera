// LayoutAddress: keeps the layout picked with the element's buttons in the
// address, as `?<data-param>=<the button's data-layout>` (the test editor's
// `test_layout`, TestsLive.Editor.TextMode), so a reload, a link shared
// and the next one opened draw the same layout. The server draws the pick
// (the buttons' own phx-click); this writes the address, in place, and
// tells the Workbench (`workbench:address`), which reads the page's
// address again. LiveLinkUrls carries the parameter on to the links that
// lead on.
//
// As it mounts it reads the address too: a layout there that the server
// did not draw (a Workbench tab opened, or restored, before the Workbench
// knew the page's address) is asked for with `data-event` {layout}, as
// its button would. Workbench editors share these element ids, so a switch of
// tab keeps the element and the hook: `data-for`, the test it draws, changing
// reads the address again. `data-read="false"` leaves the pick to the server
// (an execution's Show in Test).
export default {
  mounted() {
    this.onClick = (event) => {
      const button = event.target.closest("[data-layout]");
      if (button && this.el.contains(button)) this.write(button.dataset.layout);
    };
    this.el.addEventListener("click", this.onClick);

    this.drawnFor = this.el.dataset.for;
    this.readAddress();
  },

  updated() {
    if (this.el.dataset.for === this.drawnFor) return;
    this.drawnFor = this.el.dataset.for;
    this.readAddress();
  },

  readAddress() {
    if (this.el.dataset.read === "false") return;
    const wanted = new URL(window.location.href).searchParams.get(this.el.dataset.param);
    const drawn = this.el.querySelector("[data-layout][aria-checked='true']");
    const known = wanted && this.el.querySelector(`[data-layout="${CSS.escape(wanted)}"]`);
    if (known && (!drawn || drawn.dataset.layout !== wanted) && this.el.dataset.event) {
      this.pushEventTo(this.el, this.el.dataset.event, { layout: wanted });
    }
  },

  write(layout) {
    const param = this.el.dataset.param;
    const url = new URL(window.location.href);
    if (!param || url.searchParams.get(param) === layout) return;
    url.searchParams.set(param, layout);
    window.history.replaceState(window.history.state, "", url);
    window.dispatchEvent(new CustomEvent("workbench:address"));
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick);
  },
};
