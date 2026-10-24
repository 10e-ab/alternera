/**
 * SuggestInput: suggests values from a list under a text input (JSON paths
 * such as $.user.name, header or query parameter names).
 *
 * Sits on the input itself, which stays LiveView-controlled; the
 * suggestions come from `data-suggestions` (a JSON array of strings) and are
 * re-read on every update. The list is built inside the sibling
 * `#<input id>-suggestions` container, which the template renders empty with
 * phx-update="ignore", so LiveView leaves it to this hook. That container is
 * absolutely positioned at the left edge of the input's `relative` wrapper,
 * right under the input.
 *
 * Filtering is a case-insensitive substring match, prefix matches first.
 * Accepting a suggestion (a click, Enter on a highlighted one, or Tab, which
 * takes the top match when none is highlighted and the field is not empty)
 * sets the value and
 * dispatches an `input` event, so the input's own phx-change sends it, and a
 * `keyup` on an input with phx-keyup. Enter with nothing highlighted is left
 * alone, so it still submits free text.
 *
 * Templates render this through `<.suggest_input>`
 * (`ReactiveProxyWeb.Components.SuggestInput`), which owns the markup.
 */
const MAX_SHOWN = 200;

const SuggestInput = {
  mounted() {
    this.container = document.getElementById(`${this.el.id}-suggestions`);
    this.list = document.createElement("ul");
    this.list.setAttribute("role", "listbox");
    this.list.className =
      "hidden max-h-60 overflow-y-auto py-1 rounded border border-gray-200 bg-white shadow-lg " +
      "text-xs font-mono dark:bg-gray-800 dark:border-gray-600";
    this.container.appendChild(this.list);
    this.readSuggestions();
    this.matches = [];
    this.selected = -1;

    this.el.addEventListener("focus", () => this.show());
    this.el.addEventListener("input", () => this.show());
    this.el.addEventListener("keydown", (e) => this.keydown(e));
    this.el.addEventListener("blur", () => setTimeout(() => this.hide(), 150));
    // mousedown, not click: a click would blur the input first.
    this.list.addEventListener("mousedown", (e) => {
      const item = e.target.closest("li[data-suggestion]");
      if (!item) return;
      e.preventDefault();
      this.accept(item.dataset.suggestion);
    });
  },

  updated() {
    this.readSuggestions();
  },

  destroyed() {
    this.list.remove();
  },

  readSuggestions() {
    try {
      this.suggestions = JSON.parse(this.el.dataset.suggestions || "[]");
    } catch (error) {
      console.error("SuggestInput: data-suggestions is not JSON", error);
      this.suggestions = [];
    }
  },

  show() {
    const query = this.el.value.toLowerCase();
    const prefix = [];
    const contains = [];

    for (const suggestion of this.suggestions) {
      const lower = suggestion.toLowerCase();
      if (lower === query) continue;
      if (lower.startsWith(query)) prefix.push(suggestion);
      else if (lower.includes(query)) contains.push(suggestion);
    }

    this.matches = prefix.concat(contains).slice(0, MAX_SHOWN);
    this.selected = -1;
    this.render();
  },

  render() {
    if (this.matches.length === 0) return this.hide();

    this.list.replaceChildren(
      ...this.matches.map((suggestion, index) => {
        const item = document.createElement("li");
        item.dataset.suggestion = suggestion;
        item.title = suggestion;
        item.textContent = suggestion;
        item.setAttribute("role", "option");
        item.setAttribute("aria-selected", index === this.selected ? "true" : "false");
        item.className =
          "px-2 py-1 truncate cursor-pointer text-gray-800 dark:text-gray-200 " +
          "hover:bg-gray-100 dark:hover:bg-gray-700 " +
          (index === this.selected ? "bg-blue-100 dark:bg-blue-900/60" : "");
        return item;
      })
    );
    this.list.classList.remove("hidden");
    this.list.children[this.selected]?.scrollIntoView({ block: "nearest" });
  },

  hide() {
    this.list.classList.add("hidden");
    this.selected = -1;
  },

  visible() {
    return !this.list.classList.contains("hidden");
  },

  keydown(e) {
    if (!this.visible()) {
      if (e.key === "ArrowDown") {
        e.preventDefault();
        this.show();
      }
      return;
    }

    switch (e.key) {
      case "ArrowDown":
        e.preventDefault();
        this.selected = Math.min(this.selected + 1, this.matches.length - 1);
        this.render();
        break;
      case "ArrowUp":
        e.preventDefault();
        this.selected = Math.max(this.selected - 1, 0);
        this.render();
        break;
      case "Enter":
        if (this.selected >= 0) {
          e.preventDefault();
          this.accept(this.matches[this.selected]);
        } else {
          this.hide();
        }
        break;
      case "Tab":
        // The highlighted match, else the top one: completing is what Tab
        // means in an input like this. An empty field shows every
        // suggestion on focus, so there Tab only moves on, unless the
        // user picked one with the arrows.
        if (this.selected < 0 && this.el.value === "") {
          this.hide();
          break;
        }
        e.preventDefault();
        this.accept(this.matches[Math.max(this.selected, 0)]);
        break;
      case "Escape":
        e.preventDefault();
        this.hide();
        break;
    }
  },

  accept(suggestion) {
    this.el.value = suggestion;
    this.el.dispatchEvent(new Event("input", { bubbles: true }));
    // An input that reports on phx-keyup sees no key for a pick.
    if (this.el.hasAttribute("phx-keyup")) {
      this.el.dispatchEvent(new KeyboardEvent("keyup", { bubbles: true }));
    }
    this.hide();
    this.el.focus();
  },
};

export default SuggestInput;
