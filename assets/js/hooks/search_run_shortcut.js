/**
 * Cmd+Enter (Ctrl+Enter on Windows and Linux) runs the search on /search.
 *
 * Clicks whichever [data-search-run] button is on screen, so the shortcut does
 * what that button does in each mode and panel state: a validation error that
 * disables the button disables the shortcut too.
 *
 * Works from anywhere on the page except an open dialog, or a field outside
 * the filter panel: the assistant's composer sits on this page too.
 */

function dialogOpen() {
  return [...document.querySelectorAll('[role="dialog"][aria-modal="true"]')]
    .some((dialog) => dialog.getClientRects().length > 0);
}

function typingElsewhere() {
  const el = document.activeElement;
  if (!el) return false;
  const field =
    el.tagName === "INPUT" ||
    el.tagName === "TEXTAREA" ||
    el.tagName === "SELECT" ||
    el.isContentEditable;
  return field && !el.closest("[data-search-panel]");
}

const SearchRunShortcut = {
  mounted() {
    this.onKeydown = (event) => {
      if (event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return;
      if (event.shiftKey || event.altKey || event.repeat || event.isComposing) return;
      if (dialogOpen() || typingElsewhere()) return;

      const button = document.querySelector("[data-search-run]");
      if (!button) return;
      event.preventDefault();
      button.click();
    };
    window.addEventListener("keydown", this.onKeydown);
  },

  destroyed() {
    window.removeEventListener("keydown", this.onKeydown);
  },
};

export default SearchRunShortcut;
