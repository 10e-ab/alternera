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
//   [data-actions-keep-open] (optional, in the menu) a block whose clicks
//                           leave it open: switches
//
// With data-actions-fixed on the hook element, the menu is positioned against
// the trigger in viewport coordinates each time it opens, and closes when the
// page or a container scrolls, or the window resizes. That is for a menu
// escaping a clipping ancestor, where absolute positioning would be cut off.
// It replaces the old DropdownPosition hook, which found the trigger and menu
// by guessing ("the last child div") and could only be one hook per element —
// the reason this behaviour had to move in here rather than sit alongside.
// Without it the menu stays absolute and only flips upward on a low row.
export default {
  mounted() {
    this.menu = this.el.querySelector("[data-actions-menu]");
    this.trigger = this.el.querySelector("[data-actions-trigger]");
    this.fixed = this.el.hasAttribute("data-actions-fixed");

    // The menu's class (open or `hidden`) and, with data-actions-fixed, its
    // top/left belong to this hook once mounted. Without this, any patch of
    // the row — a stream re-render when its counters change — puts back the
    // server's `hidden` and drops the position, closing the menu under the
    // pointer. No template renders either attribute dynamically.
    if (this.menu) this.js().ignoreAttributes(this.menu, ["class", "style"]);

    this.onClick = (event) => {
      if (!this.menu) return;

      if (event.target.closest("[data-actions-trigger]")) {
        this.menu.classList.toggle("hidden");
        return;
      }

      if (!this.menu.contains(event.target)) return;
      // Switches flipped one after another: the menu waits for them.
      if (event.target.closest("[data-actions-keep-open]")) return;

      // A pick inside the menu closes it. The phx-click on the item is
      // unaffected — LiveView handles that click independently.
      //
      // Except when the item asks for confirmation. This listener is on the
      // hook element, so it runs before the window listeners that follow:
      // phoenix_html's, which shows the prompt and, on Cancel, marks the click
      // defaultPrevented and stops LiveView's from ever seeing it. Closing
      // here would take the menu away from someone who just said no, so the
      // decision waits until the dispatch is over and the answer is readable.
      if (event.target.closest("[data-confirm]")) {
        setTimeout(() => {
          if (!event.defaultPrevented) this.close();
        }, 0);
        return;
      }

      this.close();
    };

    this.onKeydown = (event) => {
      if (event.key !== "Escape" || !this.isOpen()) return;
      // Used here: what the menu sits in (the phone's drawer) stays open.
      event.preventDefault();
      this.close();
      // Escape without returning focus strands a keyboard user on a hidden
      // element; the trigger is where they were before they opened it.
      if (this.trigger) this.trigger.focus();
    };

    this.el.addEventListener("click", this.onClick);
    // A link the Workbench opened as a tab, whose click never gets here.
    this.el.addEventListener("workbench:taken", () => this.close());
    this.el.addEventListener("keydown", this.onKeydown);

    // A fixed menu is placed against the viewport once, as it opens: a
    // scroll (of the page or any container, hence capture) or a resize
    // would leave it where it was while its row moves away, and a pick
    // would act on a row it no longer sits beside. It closes instead. A
    // scroll inside the menu itself is its own.
    if (this.fixed) {
      this.onViewportChange = (event) => {
        if (!this.isOpen()) return;
        if (event.type === "scroll" && this.menu.contains(event.target)) return;
        this.close();
      };
      window.addEventListener("scroll", this.onViewportChange, true);
      window.addEventListener("resize", this.onViewportChange);
    }

    // aria-expanded has to follow the menu however it was closed — the
    // trigger, a pick, or phx-click-away, which changes the class without
    // telling this hook. Watching the class keeps one source of truth. The
    // menu is inside this element, so it cannot be replaced without the hook
    // remounting with it.
    if (this.menu) {
      this.observer = new MutationObserver(() => {
        this.syncExpanded();
        if (!this.isOpen()) return;
        if (this.fixed) this.positionMenu();
        else this.flipIfClipped();
      });
      this.observer.observe(this.menu, {
        attributes: true,
        attributeFilter: ["class"],
      });
      this.syncExpanded();
    }
  },

  destroyed() {
    if (this.observer) this.observer.disconnect();
    if (this.onViewportChange) {
      window.removeEventListener("scroll", this.onViewportChange, true);
      window.removeEventListener("resize", this.onViewportChange);
    }
  },

  positionMenu() {
    if (!this.trigger || !this.menu) return;

    const rect = this.trigger.getBoundingClientRect();
    const menuWidth = this.menu.offsetWidth || 224; // w-56

    let top = rect.bottom + 4;
    let left = Math.max(8, rect.right - menuWidth);

    // Not enough room below: flip above the trigger.
    if (top + this.menu.offsetHeight > window.innerHeight) {
      top = Math.max(8, rect.top - this.menu.offsetHeight - 4);
    }

    this.menu.style.top = `${top}px`;
    this.menu.style.left = `${left}px`;

    // `fixed` is relative to the viewport only while no ancestor has a
    // transform, filter or similar; under one it is relative to that
    // ancestor and the menu opens off by its offset. Measure where it
    // landed and take that offset back out.
    const placed = this.menu.getBoundingClientRect();
    if (placed.top !== top || placed.left !== left) {
      this.menu.style.top = `${2 * top - placed.top}px`;
      this.menu.style.left = `${2 * left - placed.left}px`;
    }
  },

  // An absolute menu on a low row opens upward, when it fits there.
  flipIfClipped() {
    this.menu.style.top = "";
    this.menu.style.bottom = "";
    const height = this.menu.offsetHeight;
    const clipped = this.menu.getBoundingClientRect().bottom > window.innerHeight;
    if (clipped && this.el.getBoundingClientRect().top >= height) {
      this.menu.style.top = "auto";
      this.menu.style.bottom = "100%";
    }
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
