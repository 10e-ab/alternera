// AccessPicker: the search box of a pipeline Access block's Groups or Clients
// picker (`AlterneraWeb.PipelinesLive.Editor.AccessFields`).
//
// The offers are unchecked checkboxes the server renders; ticking one posts
// the form, and the server moves it among the chips. This hook only filters
// them as the user types: a short list (at most `data-show-all`) is shown
// whole, a longer one only as the search narrows it. The search box has no
// name and its events stop here, so typing posts nothing.
//
// With `data-addable`, Enter (or the "Add …" row) adds what was typed when no
// offer has that name: a checked checkbox named like the offers, whose input
// event posts the form as a tick would.
const MAX_SHOWN = 50;

const AccessPicker = {
  mounted() {
    this.search = this.el.querySelector("[data-picker-search]");
    this.stop = (event) => event.stopPropagation();
    this.onInput = (event) => {
      event.stopPropagation();
      this.filter();
    };
    this.onKeydown = (event) => {
      if (event.key !== "Enter") return;
      event.preventDefault();
      event.stopPropagation();
      this.pick();
    };
    this.onAdd = () => this.add(this.query());

    this.search.addEventListener("input", this.onInput);
    this.search.addEventListener("change", this.stop);
    this.search.addEventListener("keydown", this.onKeydown);
    this.el.addEventListener("click", (event) => {
      if (event.target.closest("[data-picker-add]")) this.onAdd();
    });
    // A ticked offer becomes a chip: the search that found it is done.
    this.el.addEventListener("change", (event) => {
      if (event.target.closest("[data-picker-option]")) this.clear();
    });
    this.filter();
  },

  updated() {
    this.filter();
  },

  // Lower-cased on purpose, for adding too: only the Groups picker adds,
  // and a group name is lower-case only (the `access_groups` constraint;
  // `AccessFields.parse_groups/1` lower-cases what is posted), so the
  // "Add …" row shows the name as it will be stored.
  query() {
    return this.search.value.trim().toLowerCase();
  },

  options() {
    return Array.from(this.el.querySelectorAll("[data-picker-option]"));
  },

  filter() {
    const query = this.query();
    const options = this.options();
    const showAll = parseInt(this.el.dataset.showAll || "8", 10);
    const noun = this.el.dataset.noun || "item";
    let shown = 0;
    let matches = 0;

    for (const option of options) {
      const hit =
        query === "" ? options.length <= showAll : option.dataset.search.includes(query);
      if (hit) matches++;
      const show = hit && shown < MAX_SHOWN;
      if (show) shown++;
      option.classList.toggle("hidden", !show);
    }

    const exact = options.some((option) => option.dataset.value.toLowerCase() === query);
    const add = this.el.querySelector("[data-picker-add]");
    const canAdd = this.el.dataset.addable === "true" && query !== "" && !exact;
    if (add) {
      add.classList.toggle("hidden", !canAdd);
      const name = add.querySelector("[data-picker-add-name]");
      if (name) name.textContent = query;
    }

    const status = this.el.querySelector("[data-picker-status]");
    if (!status) return;
    if (query === "") {
      status.textContent =
        options.length > showAll ? `Type to find one of ${options.length} ${noun}s.` : "";
    } else if (matches === 0) {
      status.textContent = canAdd
        ? `No ${noun} matches. Press Enter to add it.`
        : `No ${noun} matches.`;
    } else if (matches > shown) {
      status.textContent = `${shown} of ${matches} matches shown. Type more to narrow them.`;
    } else {
      status.textContent = "";
    }
  },

  // Enter: tick the one offer left, or add what was typed.
  pick() {
    const query = this.query();
    if (query === "") return;
    const visible = this.options().filter((option) => !option.classList.contains("hidden"));
    const exact = visible.find((option) => option.dataset.value.toLowerCase() === query);
    const target = exact || (visible.length === 1 ? visible[0] : null);

    if (target) {
      target.querySelector("input[type=checkbox]").click();
      this.clear();
    } else if (this.el.dataset.addable === "true") {
      this.add(query);
    }
  },

  add(value) {
    if (!value) return;
    const form = this.el.closest("form");
    if (!form) return;
    const input = document.createElement("input");
    input.type = "checkbox";
    input.name = this.el.dataset.name;
    input.value = value;
    input.checked = true;
    input.hidden = true;
    this.el.appendChild(input);
    // LiveView reads the form as the event is handled, so the post has the
    // value by the time this returns. The input then goes: an accepted name
    // comes back as a chip, and a refused one (the server says why) must
    // not ride along on every later post, with no chip to remove it by.
    input.dispatchEvent(new Event("input", { bubbles: true }));
    input.remove();
    this.clear();
  },

  clear() {
    this.search.value = "";
    this.filter();
    this.search.focus();
  },

  destroyed() {
    this.search.removeEventListener("input", this.onInput);
    this.search.removeEventListener("change", this.stop);
    this.search.removeEventListener("keydown", this.onKeydown);
  },
};

export default AccessPicker;
