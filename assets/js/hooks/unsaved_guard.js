// Drawn only while something on the page has unsaved changes held by the server,
// which a reload or a navigation would lose: the browser asks first. A reload, a
// closed tab or an ordinary link ask through `beforeunload`; a LiveView
// navigation (`data-phx-link="redirect"`) never fires it, so a click on one asks
// through `confirm`, as `data-confirm` does. A patch stays on the page.
export default {
  mounted() {
    this.onBeforeUnload = (event) => {
      event.preventDefault();
      event.returnValue = "";
    };
    this.onClick = (event) => {
      const link = event.target.closest?.('a[data-phx-link="redirect"]');
      if (link && !window.confirm(this.el.dataset.message)) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    window.addEventListener("beforeunload", this.onBeforeUnload);
    // Capturing, ahead of LiveView's own listener.
    window.addEventListener("click", this.onClick, true);
  },
  destroyed() {
    window.removeEventListener("beforeunload", this.onBeforeUnload);
    window.removeEventListener("click", this.onClick, true);
  },
};
