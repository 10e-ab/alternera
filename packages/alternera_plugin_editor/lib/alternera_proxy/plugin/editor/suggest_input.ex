defmodule AlterneraProxy.Plugin.Editor.SuggestInput do
  @moduledoc """
  A text input that suggests values from a list in a dropdown right under
  its left edge: header and query parameter names, JSON paths, store names,
  `{{VARIABLE}}` references.

  The list is a colocated hook's, written in the template below: the hook sits on the input, reads `data-suggestions` (a JSON array of
  strings) on every update and builds the dropdown inside the sibling
  `#<id>-suggestions` container, which is rendered empty with
  `phx-update="ignore"` so LiveView leaves it to the hook. This component
  owns that contract: the `relative` wrapper, the container's id and
  placement, the JSON and `autocomplete="off"`.

  A native `<datalist>` is not used because the browser places its popup
  itself, off to the right on a wide input.

  Accepting a suggestion sets the value and dispatches `input` (so a
  `phx-change` sends it) and, on an input with `phx-keyup`, a `keyup` too.
  A `phx-blur` input reports when it loses focus, as with typed text.

  `mode` says what a pick completes: the whole value (`"value"`), the item
  of a comma-separated list the cursor is in (`"list"`), or a `{{NAME`
  reference before the cursor, written out as `{{NAME}}` (`"variable"`).

  Without suggestions (`nil` or `[]`) the input renders plain, with no
  hook. The wrapper is rendered either way, so layout classes belong on
  `wrapper_class`, and the input usually takes `w-full`.
  """
  use Phoenix.Component

  # A colocated hook's name, which the compiler writes for a literal `.SuggestInput`
  # only: this one is an expression, because an input without suggestions has none.
  @hook "#{inspect(__MODULE__)}.SuggestInput"

  @doc """
  A text input with a suggestion dropdown.

  `suggestions` is a list of strings, or the list already JSON-encoded
  (for a caller that encodes once and shares it between many inputs). An
  entry may also be a map `%{value: ..., label: ..., description: ...}`:
  the label (default: the value) is shown, with the description on a line
  under it.
  The inner block renders inside the wrapper, after the input.

  ## Examples

      <.suggest_input
        id="header-name"
        name="header_name"
        value={@name}
        suggestions={@header_names}
        phx-change="change"
        class="w-full font-mono"
      />
  """
  attr :id, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "text"

  attr :suggestions, :any,
    default: nil,
    doc: "a list of strings or option maps, the same list as JSON, or nil/[] for none"

  attr :mode, :string, default: "value", values: ~w(value list variable)

  attr :class, :any, default: nil, doc: "the input's classes"
  attr :wrapper_class, :any, default: nil, doc: "classes beside `relative` on the wrapper"

  attr :rest, :global,
    include: ~w(name placeholder disabled readonly required form spellcheck maxlength autofocus)

  slot :inner_block

  def suggest_input(assigns) do
    assigns = assigns |> assign(:json, encode(assigns.suggestions)) |> assign(:hook, @hook)

    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SuggestInput">
      /**
       * SuggestInput: suggests values from a list under a text input (JSON paths
       * such as $.user.name, header or query parameter names, {{VARIABLE}}
       * references).
       *
       * Sits on the input itself, which stays LiveView-controlled; the
       * suggestions come from `data-suggestions` and are re-read on every update.
       * Each is a string, or an object `{value, label, description}` whose label
       * (default: the value) is shown with the description on a second line. The
       * list is built inside the sibling `#<input id>-suggestions` container, which
       * the template renders empty with phx-update="ignore", so LiveView leaves it
       * to this hook. That container is absolutely positioned at the left edge of
       * the input's `relative` wrapper, right under the input.
       *
       * `data-suggest-mode` says which part of the value is completed:
       *
       *   * `value` (default): the whole value;
       *   * `list`: the item of a comma-separated list the cursor is in;
       *   * `variable`: a `{{NAME` reference just before the cursor, which a pick
       *     completes to `{{NAME}}` (replacing the rest of the name and its `}}`
       *     when the cursor is inside one). Nothing is offered outside one, and the top
       *     match starts highlighted, so Enter inserts it.
       *
       * Filtering is a case-insensitive substring match on the value, prefix
       * matches first. Accepting a suggestion (a click, Enter on a highlighted one,
       * or Tab, which takes the top match when none is highlighted and something
       * has been typed) writes it into
       * the value, puts the cursor after it and dispatches an `input` event, so the
       * input's own phx-change sends it, and a `keyup` on an input with phx-keyup;
       * a phx-blur input reports when it loses focus. Enter with nothing
       * highlighted is left alone, so it still submits free text.
       *
       * Templates render this through `<.suggest_input>`
       * (`AlterneraProxy.Plugin.Editor.SuggestInput`), which owns the markup.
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
          this.el.addEventListener("click", () => this.visible() && this.show());
          this.el.addEventListener("keydown", (e) => this.keydown(e));
          this.el.addEventListener("blur", () => setTimeout(() => this.hide(), 150));
          // mousedown, not click: a click would blur the input first.
          this.list.addEventListener("mousedown", (e) => {
            const item = e.target.closest("li[data-index]");
            if (!item) return;
            e.preventDefault();
            this.accept(this.matches[Number(item.dataset.index)]);
          });
        },

        updated() {
          this.readSuggestions();
        },

        destroyed() {
          this.list.remove();
        },

        readSuggestions() {
          this.mode = this.el.dataset.suggestMode || "value";

          let raw;
          try {
            raw = JSON.parse(this.el.dataset.suggestions || "[]");
          } catch (error) {
            console.error("SuggestInput: data-suggestions is not JSON", error);
            raw = [];
          }

          this.suggestions = raw.map((s) =>
            typeof s === "string" ? { value: s, label: s } : { label: s.value, ...s }
          );
        },

        // The part of the value a pick replaces, `{start, end, query}`, or null
        // when the cursor is where this mode offers nothing.
        token() {
          const value = this.el.value;
          const cursor = this.el.selectionStart ?? value.length;

          switch (this.mode) {
            case "list": {
              const before = cursor === 0 ? 0 : value.lastIndexOf(",", cursor - 1) + 1;
              const after = value.indexOf(",", cursor);
              const end = after === -1 ? value.length : after;
              const item = value.slice(before, end);
              const start = before + item.length - item.trimStart().length;
              return { start, end, query: value.slice(start, Math.max(start, cursor)) };
            }
            case "variable": {
              const match = value.slice(0, cursor).match(/\{\{([A-Za-z0-9_]*)$/);
              if (!match) return null;
              // The rest of a name the cursor sits in, and its closing braces, are
              // replaced too, so a pick inside `{{OLD_NAME}}` leaves one reference.
              const rest = value.slice(cursor).match(/^[A-Za-z0-9_]*(\}\})?/)[0];
              return { start: cursor - match[0].length, end: cursor + rest.length, query: match[1] };
            }
            default:
              return { start: 0, end: value.length, query: value };
          }
        },

        show() {
          const token = this.token();
          if (!token) return this.hide();

          const query = token.query.toLowerCase();
          const prefix = [];
          const contains = [];
          // A list does not offer what it already holds.
          const taken =
            this.mode === "list"
              ? new Set(this.el.value.split(",").map((item) => item.trim().toLowerCase()))
              : new Set();

          for (const suggestion of this.suggestions) {
            const lower = suggestion.value.toLowerCase();
            if (lower === query && this.mode !== "variable") continue;
            if (taken.has(lower)) continue;
            if (lower.startsWith(query)) prefix.push(suggestion);
            else if (lower.includes(query)) contains.push(suggestion);
          }

          this.matches = prefix.concat(contains).slice(0, MAX_SHOWN);
          this.selected = this.mode === "variable" && this.matches.length > 0 ? 0 : -1;
          this.render();
        },

        render() {
          if (this.matches.length === 0) return this.hide();

          this.list.replaceChildren(
            ...this.matches.map((suggestion, index) => {
              const item = document.createElement("li");
              item.dataset.index = index;
              item.title = suggestion.description
                ? `${suggestion.label}\n${suggestion.description}`
                : suggestion.label;
              item.setAttribute("role", "option");
              item.setAttribute("aria-selected", index === this.selected ? "true" : "false");
              item.className =
                "px-2 py-1 cursor-pointer text-gray-800 dark:text-gray-200 " +
                "hover:bg-gray-100 dark:hover:bg-gray-700 " +
                (index === this.selected ? "bg-blue-100 dark:bg-blue-900/60" : "");

              const label = document.createElement("div");
              label.className = "truncate";
              label.textContent = suggestion.label;
              item.appendChild(label);

              if (suggestion.description) {
                const description = document.createElement("div");
                description.className = "truncate font-sans text-gray-500 dark:text-gray-400";
                description.textContent = suggestion.description;
                item.appendChild(description);
              }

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
              // means in an input like this. An empty field (or list item) shows
              // every suggestion on focus, so there Tab only moves on, unless the
              // user picked one with the arrows.
              if (this.selected < 0 && (this.token()?.query ?? "") === "") {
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
          const token = this.token() || { start: 0, end: this.el.value.length };
          const text = this.mode === "variable" ? `{{${suggestion.value}}}` : suggestion.value;
          const value = this.el.value;

          this.el.value = value.slice(0, token.start) + text + value.slice(token.end);
          const cursor = token.start + text.length;
          this.el.setSelectionRange?.(cursor, cursor);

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
    </script>
    <div class={["relative", @wrapper_class]}>
      <input
        type={@type}
        id={@id}
        value={@value}
        phx-hook={@json && @hook}
        data-suggestions={@json}
        data-suggest-mode={@json && @mode != "value" && @mode}
        autocomplete="off"
        class={@class}
        {@rest}
      />
      <div
        :if={@json}
        id={"#{@id}-suggestions"}
        phx-update="ignore"
        class="absolute left-0 top-full z-30 mt-1 min-w-full w-max max-w-[max(100%,24rem)]"
      >
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp encode(nil), do: nil
  defp encode([]), do: nil
  defp encode(list) when is_list(list), do: Jason.encode!(list)
  defp encode(json) when is_binary(json), do: json
end
