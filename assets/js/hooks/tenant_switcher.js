/**
 * Alpine data component for the tenant-switcher dropdown.
 * Handles open/close state and keyboard navigation (ArrowDown/Up/Enter/Escape).
 *
 * Registered as Alpine.data('tenantSwitcher', tenantSwitcherData) in app.js.
 */
export function tenantSwitcherData() {
  return {
    open: false,
    activeIndex: -1,

    toggle() {
      this.open = !this.open;
      this.activeIndex = -1;
      if (this.open) {
        this.$nextTick(() => this.$el.focus());
      }
    },

    close() {
      this.open = false;
      this.activeIndex = -1;
    },

    handleKey(event) {
      if (event.key === "Escape" && this.open) {
        event.preventDefault();
        event.stopPropagation();
        this.close();
        return;
      }

      if (!this.open) return;

      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        event.stopPropagation();
        const items = Array.from(this.$el.querySelectorAll("[data-tenant-item]"));
        if (items.length === 0) return;
        if (event.key === "ArrowDown") {
          this.activeIndex = (this.activeIndex + 1) % items.length;
        } else {
          this.activeIndex = (this.activeIndex - 1 + items.length) % items.length;
        }
        return;
      }

      if (event.key === "Enter") {
        event.preventDefault();
        event.stopPropagation();
        if (this.activeIndex >= 0) {
          const items = Array.from(this.$el.querySelectorAll("[data-tenant-item]"));
          // A tenant row holds an anchor; the "Make this my default" footer
          // holds a submit button, because promoting a tenant is a write and
          // posts a form. Both are activated the same way — a click on a
          // submit button submits its form even though close() has just
          // hidden the panel, since display has no bearing on a synthetic
          // click's default action.
          const target = items[this.activeIndex]?.querySelector("a, button");
          this.close();
          if (target) target.click();
        } else {
          this.close();
        }
      }
    },

    // x-bind:style on each row; `$el` is the row. A method because Alpine's
    // CSP build evaluates a dotted path only (see command_palette.js).
    rowOutline() {
      return this.activeIndex === parseInt(this.$el.dataset.tenantIndex, 10)
        ? "outline: 2px solid rgb(96 165 250); outline-offset: -2px;"
        : "";
    },
  };
}

// LiveView hook — the switcher sits in the page container, which a live
// navigation replaces, and Alpine only tears down a removed node it
// initialised itself. Without this the old switcher's click.away listener
// stays on document, holding the replaced page alive, once per navigation.
export const TenantSwitcherHook = {
  destroyed() {
    window.Alpine?.destroyTree(this.el);
  },
};
