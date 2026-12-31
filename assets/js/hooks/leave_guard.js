// Drawn only while an item's own page (ItemLive) has unsaved changes that
// leaving would lose. LiveView asks before every navigation it makes for a
// link, Back or Forward (`phx:before-navigate`, which puts Back's entry back
// when it is refused): refused here, and the page is told where it led, for
// its dialog. A reload, a closed tab or an ordinary link asks through
// `beforeunload`, in the browser's words. A link the Workbench opens as a
// tab never gets here.

// The mounted hook, at most one: a page has one item.
let active = null;

// Whether going to `href` leaves the page `path` names. A patch can change the
// page's own query under it; anything else draws the page anew, also at the
// same path (another new test, another tenant).
export function leaves(href, path, base, patch = false) {
  return !patch || new URL(href, base).pathname !== new URL(path, base).pathname;
}

// For a navigation LiveView does not ask about (`js().navigate`,
// "workbench:navigate"): true when the page asks the user instead.
export function heldBack(href, patch = false) {
  if (!active || !leaves(href, active.el.dataset.path, window.location.href, patch)) return false;
  active.pushEvent("leave_page", { href: new URL(href, window.location.href).href });
  return true;
}

export default {
  mounted() {
    active = this;
    this.onNavigate = (e) => {
      if (heldBack(e.detail.href, e.detail.patch)) e.preventDefault();
    };
    this.onUnload = (e) => {
      e.preventDefault();
      e.returnValue = "";
    };
    window.addEventListener("phx:before-navigate", this.onNavigate);
    window.addEventListener("beforeunload", this.onUnload);
  },
  destroyed() {
    if (active === this) active = null;
    window.removeEventListener("phx:before-navigate", this.onNavigate);
    window.removeEventListener("beforeunload", this.onUnload);
  },
};
