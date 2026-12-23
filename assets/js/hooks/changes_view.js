// ChangesView: remembers per browser how a request's Changes tab draws a
// change, inline or side by side (RequestLive.Changes.changes_tab/1). On
// the segmented control (#changes-view), whose data-view is the view the
// server drew. When the tab is drawn with another view than the stored
// one, it asks the server for the stored one; each pick is stored.
//
// localStorage["alternera-changes-view"] is "inline" or "side"; nothing
// stored (or no storage) keeps the server's default, side by side.

const KEY = "alternera-changes-view";
const VIEWS = ["inline", "side"];

function read() {
  try {
    return localStorage.getItem(KEY);
  } catch (err) {
    console.warn("ChangesView: could not read the stored view", err);
    return null;
  }
}

function write(view) {
  try {
    localStorage.setItem(KEY, view);
  } catch (err) {
    console.warn("ChangesView: could not store the view", err);
  }
}

export default {
  mounted() {
    const stored = read();

    if (VIEWS.includes(stored) && stored !== this.el.dataset.view) {
      this.pushEvent("changes_view", { view: stored });
    }

    this.onClick = (event) => {
      const button = event.target.closest("[phx-value-view]");
      if (button && VIEWS.includes(button.getAttribute("phx-value-view"))) {
        write(button.getAttribute("phx-value-view"));
      }
    };
    this.el.addEventListener("click", this.onClick);
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick);
  },
};
