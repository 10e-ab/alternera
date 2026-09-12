// Opens and closes a row's actions menu.
//
// Only the two things the framework cannot express live here:
//
//   * opening. JS.toggle needs a selector for the menu, and there is no
//     "my sibling" scope — only {:inner, …} (within the interacted element)
//     and {:closest, …} (an ancestor). From the trigger, the menu is neither.
//     Naming it meant interpolating the exchange id into the command.
//   * closing when an item is picked. That is per-item, and a JS command piped
//     onto every item is what made this expensive: a serialised command is an
//     attribute value, so every `"` in its JSON becomes `&quot;`, and the menu
//     carries up to thirteen items. Streams keep no fingerprints, so the whole
//     lot travelled again on every expand. One delegated listener replaces it.
//
// Dismissal on an outside click stays with phx-click-away on the element, which
// can say {:inner, "[data-actions-menu]"} without naming the row: it is
// framework-native, uses LiveView's single delegated listener rather than one
// per dropdown, and is cheap because it is paid once per menu, not per item.
//
// It must be JS.add_class("hidden") and NOT JS.hide. Visibility here is the
// `hidden` class the server renders and this hook toggles; JS.hide instead sets
// an inline `display: none`, which the class cannot undo — one outside click
// and the trigger could never reopen the menu again.
//
// This is a disclosure, not an ARIA menu: the items are ordinary buttons
// reachable with Tab. role="menu"/"menuitem" would promise arrow-key roving
// focus that is not implemented, which reads worse than not claiming it.
//
// Expects, inside the hook element:
//   [data-actions-trigger]  the button that opens the menu
//   [data-actions-menu]     the menu, hidden with Tailwind's `hidden`
export default {
  mounted() {
    this.menu = this.el.querySelector("[data-actions-menu]");
    this.trigger = this.el.querySelector("[data-actions-trigger]");

    this.onClick = (event) => {
      if (!this.menu) return;

      if (event.target.closest("[data-actions-trigger]")) {
        this.menu.classList.toggle("hidden");
        return;
      }

      // A pick inside the menu closes it. The phx-click on the item is
      // unaffected — LiveView handles that click independently.
      if (this.menu.contains(event.target)) this.close();
    };

    this.onKeydown = (event) => {
      if (event.key !== "Escape" || !this.isOpen()) return;
      this.close();
      // Escape without returning focus strands a keyboard user on a hidden
      // element; the trigger is where they were before they opened it.
      if (this.trigger) this.trigger.focus();
    };

    this.el.addEventListener("click", this.onClick);
    this.el.addEventListener("keydown", this.onKeydown);

    // aria-expanded has to follow the menu however it was closed — the
    // trigger, a pick, or phx-click-away, which changes the class without
    // telling this hook. Watching the class keeps one source of truth. The
    // menu is inside this element, so it cannot be replaced without the hook
    // remounting with it.
    if (this.menu) {
      this.observer = new MutationObserver(() => this.syncExpanded());
      this.observer.observe(this.menu, {
        attributes: true,
        attributeFilter: ["class"],
      });
      this.syncExpanded();
    }
  },

  destroyed() {
    if (this.observer) this.observer.disconnect();
  },

  isOpen() {
    return !!this.menu && !this.menu.classList.contains("hidden");
  },

  close() {
    if (this.menu) this.menu.classList.add("hidden");
  },

  syncExpanded() {
    if (this.trigger) {
      this.trigger.setAttribute("aria-expanded", this.isOpen() ? "true" : "false");
    }
  },
};
