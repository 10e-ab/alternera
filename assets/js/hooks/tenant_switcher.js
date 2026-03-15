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
          const link = items[this.activeIndex]?.querySelector("a");
          this.close();
          if (link) link.click();
        } else {
          this.close();
        }
      }
    },
  };
}
