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
// Expects, inside the hook element:
//   [data-actions-trigger]  the button that opens the menu
//   [data-actions-menu]     the menu, hidden with Tailwind's `hidden`
export default {
  mounted() {
    this.menu = this.el.querySelector("[data-actions-menu]");

    this.onClick = (event) => {
      if (!this.menu) return;

      if (event.target.closest("[data-actions-trigger]")) {
        this.menu.classList.toggle("hidden");
        return;
      }

      // A pick inside the menu closes it. The phx-click on the item is
      // unaffected — LiveView handles that click independently.
      if (this.menu.contains(event.target)) this.menu.classList.add("hidden");
    };

    this.el.addEventListener("click", this.onClick);
  },
};
