// Drawn only while something on the page has unsaved changes held by the server,
// which a reload or a navigation would lose: the browser asks first. A reload, a
// closed tab or an ordinary link ask through `beforeunload`; a LiveView
// navigation (`data-phx-link="redirect"`) never fires it, so a click on one asks
// through `confirm`, as `data-confirm` does. A patch stays on the page, and so
// does a link the Workbench opens as a tab. Two of these can be drawn at once
// (a flow test's bar, its text); one answer does for both.
import { takesClick } from "./workbench";
import { asksTenantSwitch } from "./workbench_state";

// In development, phoenix_live_reload reloads the page when a web file
// changes. A guard marked `data-survives-reload` protects a draft stored on
// the server (a pipeline's `Editing.Draft`), which comes back after the
// reload, so that reload does not ask for it; a guard over changes held only
// by the LiveView or the browser still asks. `app.js` calls this when the
// reloader's `assets_change` arrives, a moment before it reloads; a
// stylesheet-only change swaps CSS without reloading, so the window closes
// again on its own.
let liveReloadUntil = 0;

export function allowLiveReload() {
  liveReloadUntil = Date.now() + 3000;
}

export default {
  mounted() {
    this.onBeforeUnload = (event) => {
      if ("survivesReload" in this.el.dataset && Date.now() < liveReloadUntil) return;
      event.preventDefault();
      event.returnValue = "";
    };
    this.onClick = (event) => {
      const link = event.target.closest?.('a[data-phx-link="redirect"]');
      if (!link || event.unsavedGuardAsked || takesClick(event)) return;
      event.unsavedGuardAsked = true;
      if (!window.confirm(this.el.dataset.message)) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    // `data-tenant`: a navigation keeps the changes, but the tenant switcher
    // puts them out of sight until the user is back in that tenant. A click
    // that opens another browser tab leaves nothing.
    this.onTenantClick = (event) => {
      const link = event.target.closest?.("a[data-tenant-switch]");
      if (event.unsavedGuardAsked || !asksTenantSwitch(event, link, this.el.dataset.tenant)) return;
      event.unsavedGuardAsked = true;
      if (!window.confirm(this.el.dataset.tenantMessage)) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    window.addEventListener("click", this.onTenantClick, true);
    window.addEventListener("beforeunload", this.onBeforeUnload);
    // `data-reload-only`: changes a LiveView navigation keeps (a Workbench
    // tab's, which outlives the page), so only a reload or a closed tab asks.
    // Capturing, ahead of LiveView's own listener.
    if (!("reloadOnly" in this.el.dataset)) window.addEventListener("click", this.onClick, true);
  },
  destroyed() {
    window.removeEventListener("beforeunload", this.onBeforeUnload);
    window.removeEventListener("click", this.onClick, true);
    window.removeEventListener("click", this.onTenantClick, true);
  },
};
