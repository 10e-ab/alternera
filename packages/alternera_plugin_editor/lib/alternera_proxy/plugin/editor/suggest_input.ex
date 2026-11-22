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
  of a comma-separated list the cursor is in (`"list"`), the line the
  cursor is in, for a textarea of one item per line (`"lines"`), a `{{NAME`
  reference before the cursor, written out as `{{NAME}}` (`"variable"`),
  or a `${ref` reference before the cursor, written out as `${ref}`
  (`"template"`, the references `TemplateSuggestions` lists). A template
  field also shows the whole list while it is empty, so the references
  can be found without knowing to type `${`; an entry with `literal: true`
  there is a whole value (a header's typical value, a constant such as
  `true`), offered while the
  field holds no `${` and written out as it is.

  `type="textarea"` renders a textarea in the input's place, for a value
  that may run over lines (the hook reads its `value` and `selectionStart`
  as an input's); there Enter with nothing highlighted is a new line and
  the arrow keys move between lines until the list is open.

  Without suggestions (`nil` or `[]`) the hook is still attached and
  shows nothing: LiveView starts a hook only on an element it adds, so an
  input whose suggestions arrive later (a To picker switched to another
  kind) would otherwise never get its dropdown. The wrapper is rendered
  either way, so layout classes belong on `wrapper_class`, and the input
  usually takes `w-full`.
  """
  use Phoenix.Component

  # A colocated hook's name, which the compiler writes for a literal `.SuggestInput`
  # only: this one is an expression.
  @hook "#{inspect(__MODULE__)}.SuggestInput"

  @doc """
  A text input with a suggestion dropdown.

  `suggestions` is a list of strings, or the list already JSON-encoded
  (for a caller that encodes once and shares it between many inputs). An
  entry may also be a map `%{value: ..., label: ..., description: ...}`:
  the label (default: the value) is shown, with the description on a line
  under it. A `search` text is matched too, after the value: an entry
  whose value is a generated name is found by the name people know it by
  (a proxy user by its display name). In `"template"` mode an entry with `literal: true` is written
  as its value, not as a `${value}` reference.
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

  attr :type, :string,
    default: "text",
    doc: ~s(the input's type, or "textarea" for a textarea in its place)

  attr :suggestions, :any,
    default: nil,
    doc: "a list of strings or option maps, the same list as JSON, or nil/[] for none"

  attr :mode, :string, default: "value", values: ~w(value list lines variable template)

  attr :class, :any, default: nil, doc: "the input's classes"
  attr :wrapper_class, :any, default: nil, doc: "classes beside `relative` on the wrapper"

  attr :rest, :global,
    include:
      ~w(name placeholder disabled readonly required form spellcheck maxlength autofocus rows)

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
       * the input's `relative` wrapper, right under the input. Where the browser
       * has popovers, the list is one (`popover="manual"`, in the top layer):
       * a scrolling step panel or a dialog around the input would clip it
       * otherwise. It is then placed by hand at the input (`place()`), under it,
       * or above it when there is more room there, and follows it while the
       * page or a panel scrolls, hidden while the input is scrolled out of
       * view (`inView()`).
       *
       * `data-suggest-mode` says which part of the value is completed:
       *
       *   * `value` (default): the whole value;
       *   * `list`: the item of a comma-separated list the cursor is in;
       *   * `lines`: the same for a list of one item per line (a textarea);
       *   * `variable`: a `{{NAME` reference just before the cursor, which a pick
       *     completes to `{{NAME}}` (replacing the rest of the name and its `}}`
       *     when the cursor is inside one). Nothing is offered outside one, and the top
       *     match starts highlighted, so Enter inserts it.
       *   * `template`: the same for a `${ref` reference, completed to `${ref}`.
       *     An empty field offers the whole list too, and so does a bare word of
       *     two letters or more before the cursor (`ste`), which a pick replaces
       *     with the reference; in both nothing starts highlighted, so Tab moves
       *     on and Enter keeps the typed text. An entry marked `literal: true`
       *     is a whole value instead (a header's typical value, a constant such
       *     as `true`): its value or label is matched against the whole field, offered only
       *     while the field holds no `${`, and a pick replaces the field with
       *     it, without braces.
       *
       * Filtering is fuzzy and case-insensitive: a suggestion matches when the
       * typed letters appear in its value in order, not necessarily together
       * (`sreq` finds `steps.parse-request.request`). Prefix matches come first,
       * then other substring matches, then the scattered ones, the tightest
       * first and a letter at the start of a word (after `.`, `-`, `_`, `/`)
       * counting as tighter; the matched letters are shown in bold. Accepting a suggestion (a click, Enter on a highlighted one,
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
      const WORD_START = /[.\-_/\s:]/;

      // How `text` matches `query` (both lower case), or null: `tier` 0 for a
      // prefix, 1 for a substring, 2 for the letters in order with gaps;
      // `score` orders within a tier (lower first); `indices` are the matched
      // letters' positions.
      function fuzzy(text, query) {
        if (query === "") return { tier: 0, score: 0, indices: [] };

        const at = text.indexOf(query);
        if (at !== -1) {
          const indices = Array.from(query, (_c, i) => at + i);
          if (at === 0) return { tier: 0, score: 0, indices };
          // A substring at a word's start before one inside a word.
          const boundary = WORD_START.test(text[at - 1]) ? 0 : 1000;
          return { tier: 1, score: boundary + at, indices };
        }

        // Letters in order, each taken at a word's start when one follows
        // before the next letter could be matched, else at its first place.
        const indices = [];
        let from = 0;
        for (const c of query) {
          let found = -1;
          for (let i = from; i < text.length; i++) {
            if (text[i] !== c) continue;
            if (found === -1) found = i;
            if (i === 0 || WORD_START.test(text[i - 1])) {
              found = i;
              break;
            }
          }
          if (found === -1) return null;
          indices.push(found);
          from = found + 1;
        }

        const span = indices[indices.length - 1] - indices[0];
        const starts = indices.filter((i) => i === 0 || WORD_START.test(text[i - 1])).length;
        return { tier: 2, score: span - 2 * starts, indices };
      }

      // The label as text nodes, the matched letters in bold. The indices are
      // in the value; a label that shows the value inside it (`${value}`)
      // is offset to it, and one that does not is shown plain.
      function marked({ label, value, indices }) {
        const offset = label.toLowerCase().indexOf(value.toLowerCase());
        if (!indices || indices.length === 0 || offset === -1) return [label];

        const bold = new Set(indices.map((i) => i + offset));
        const parts = [];
        let run = "";
        let runBold = false;
        const flush = () => {
          if (run === "") return;
          if (runBold) {
            const b = document.createElement("span");
            b.className = "font-bold text-blue-700 dark:text-blue-300";
            b.textContent = run;
            parts.push(b);
          } else {
            parts.push(document.createTextNode(run));
          }
          run = "";
        };
        Array.from(label).forEach((c, i) => {
          if (bold.has(i) !== runBold) {
            flush();
            runBold = bold.has(i);
          }
          run += c;
        });
        flush();
        return parts;
      }

      const SuggestInput = {
        mounted() {
          this.container = document.getElementById(`${this.el.id}-suggestions`);
          this.list = document.createElement("ul");
          this.list.setAttribute("role", "listbox");
          this.list.className =
            "hidden max-h-60 overflow-y-auto py-1 rounded border border-gray-200 bg-white shadow-lg " +
            "text-xs font-mono dark:bg-gray-800 dark:border-gray-600";
          this.container.appendChild(this.list);
          this.popover = typeof this.list.showPopover === "function";
          if (this.popover) {
            this.list.setAttribute("popover", "manual");
            // The popover's own box (`inset: 0`, `margin: auto`, a border and
            // padding of the UA sheet) gives way to the list's.
            Object.assign(this.list.style, { inset: "auto", margin: "0", position: "fixed" });
          }
          this.reposition = () => this.place();
          this.clippers = [];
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
          this.unfollow();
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
            case "list":
            case "lines": {
              const sep = this.separator();
              const before = cursor === 0 ? 0 : value.lastIndexOf(sep, cursor - 1) + 1;
              const after = value.indexOf(sep, cursor);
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
            case "template": {
              if (value === "") return { start: 0, end: 0, query: "", loose: true };
              const before = value.slice(0, cursor);
              const match = before.match(/\$\{([^}\s]*)$/);
              if (match) {
                const rest = value.slice(cursor).match(/^[^}\s]*\}?/)[0];
                return { start: cursor - match[0].length, end: cursor + rest.length, query: match[1] };
              }
              // A bare word, not inside a reference that is already closed.
              const word = before.match(/[A-Za-z0-9_.\-]{2,}$/);
              if (!word || /\$\{[^}]*$/.test(before.slice(0, word.index))) return null;
              const rest = value.slice(cursor).match(/^[A-Za-z0-9_.\-]*/)[0];
              return {
                start: cursor - word[0].length,
                end: cursor + rest.length,
                query: word[0],
                loose: true
              };
            }
            default:
              return { start: 0, end: value.length, query: value };
          }
        },

        show() {
          const token = this.token();
          // A template field's whole values, matched against all of it.
          const whole =
            this.mode === "template" && !this.el.value.includes("${")
              ? this.el.value.toLowerCase()
              : null;
          if (!token && whole === null) return this.hide();

          const query = token ? token.query.toLowerCase() : null;
          const ranked = [];
          // A list does not offer what it already holds.
          const taken =
            this.mode === "list" || this.mode === "lines"
              ? new Set(
                  this.el.value.split(this.separator()).map((item) => item.trim().toLowerCase())
                )
              : new Set();

          this.suggestions.forEach((suggestion, order) => {
            const lower = suggestion.value.toLowerCase();
            if (suggestion.literal) {
              if (whole === null || lower === whole) return;
              // A literal whose label names it in words (`Method and full URL`)
              // is found by those words too; it is then shown unmarked.
              const match =
                fuzzy(lower, whole) ||
                (suggestion.label && suggestion.label !== suggestion.value
                  ? fuzzy(suggestion.label.toLowerCase(), whole) && { tier: 2, score: 0, indices: [] }
                  : null);
              if (match) ranked.push({ suggestion, order, ...match });
              return;
            }
            if (query === null) return;
            if (lower === query && !this.reference()) return;
            if (taken.has(lower)) return;
            // An entry found by other words too (a proxy user's display name
            // beside its generated username) ranks after every match of its
            // value, and is shown unmarked.
            const match =
              fuzzy(lower, query) ||
              (suggestion.search && fuzzy(suggestion.search.toLowerCase(), query)
                ? { tier: 3, score: 0, indices: [] }
                : null);
            if (match) ranked.push({ suggestion, order, ...match });
          });

          ranked.sort((a, b) => a.tier - b.tier || a.score - b.score || a.order - b.order);
          this.matches = ranked.slice(0, MAX_SHOWN).map(({ suggestion, indices }) => ({
            ...suggestion,
            indices
          }));
          this.selected =
            this.reference() && token && !token.loose && this.matches.length > 0 ? 0 : -1;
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
              label.append(...marked(suggestion));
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
          if (this.popover) {
            if (!this.list.matches(":popover-open")) this.list.showPopover();
            this.place();
            this.follow();
          }
          this.list.children[this.selected]?.scrollIntoView({ block: "nearest" });
        },

        // The popover list at the input: as wide as the input at least (24rem
        // at most, unless the input is wider), under it, or above it when the
        // room below is short and there is more above, never past the window.
        place() {
          const rect = this.el.getBoundingClientRect();

          // Out of the top layer the list would be clipped with the input;
          // in it, it hides while the input is scrolled out of view.
          if (!this.inView(rect)) {
            this.list.style.visibility = "hidden";
            return;
          }
          this.list.style.visibility = "";

          const gap = 4;
          const margin = 8;
          const style = this.list.style;

          style.minWidth = `${rect.width}px`;
          style.width = "max-content";
          style.maxWidth = `${Math.min(Math.max(rect.width, 384), window.innerWidth - 2 * margin)}px`;

          const below = window.innerHeight - rect.bottom - gap - margin;
          const above = rect.top - gap - margin;
          const wanted = Math.min(this.list.scrollHeight, 240);
          const up = below < wanted && above > below;

          style.maxHeight = `${Math.max(Math.min(240, up ? above : below), 48)}px`;
          style.top = up ? "auto" : `${rect.bottom + gap}px`;
          style.bottom = up ? `${window.innerHeight - rect.top + gap}px` : "auto";

          const width = this.list.offsetWidth;
          style.left = `${Math.max(margin, Math.min(rect.left, window.innerWidth - width - margin))}px`;
        },

        // Whether the input shows: inside the window and inside every
        // ancestor that clips what overflows it (found when the list opens).
        inView(rect) {
          const outside = (box) =>
            rect.bottom <= box.top || rect.top >= box.bottom ||
            rect.right <= box.left || rect.left >= box.right;

          if (outside({ top: 0, left: 0, bottom: window.innerHeight, right: window.innerWidth })) {
            return false;
          }
          return !this.clippers.some((el) => outside(el.getBoundingClientRect()));
        },

        // While the list is open it follows the input through any scroll (a
        // panel's too: the capture phase sees those) and a resize.
        follow() {
          if (this.following) return;
          this.following = true;
          this.clippers = [];
          for (let el = this.el.parentElement; el && el !== document.body; el = el.parentElement) {
            const style = getComputedStyle(el);
            if (/(auto|scroll|hidden|clip)/.test(style.overflowX + style.overflowY)) {
              this.clippers.push(el);
            }
          }
          window.addEventListener("scroll", this.reposition, true);
          window.addEventListener("resize", this.reposition);
        },

        unfollow() {
          if (!this.following) return;
          this.following = false;
          window.removeEventListener("scroll", this.reposition, true);
          window.removeEventListener("resize", this.reposition);
        },

        // What separates the items of a list mode.
        separator() {
          return this.mode === "lines" ? "\n" : ",";
        },

        // A mode that completes a reference inside free text.
        reference() {
          return this.mode === "variable" || this.mode === "template";
        },

        hide() {
          this.list.classList.add("hidden");
          if (this.popover && this.list.matches(":popover-open")) this.list.hidePopover();
          this.unfollow();
          this.selected = -1;
        },

        visible() {
          return !this.list.classList.contains("hidden");
        },

        keydown(e) {
          if (!this.visible()) {
            // In a textarea the arrow moves between lines.
            if (e.key === "ArrowDown" && this.el.tagName !== "TEXTAREA") {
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
              // So does a template field's bare word, which is free text until a
              // suggestion is picked on purpose.
              if (this.selected < 0 && (this.token()?.loose || (this.token()?.query ?? "") === "")) {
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
          const token =
            (!suggestion.literal && this.token()) || { start: 0, end: this.el.value.length };
          const text = suggestion.literal
            ? suggestion.value
            : this.mode === "variable"
              ? `{{${suggestion.value}}}`
              : this.mode === "template"
                ? `\${${suggestion.value}}`
                : suggestion.value;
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
        :if={@type != "textarea"}
        type={@type}
        id={@id}
        value={@value}
        phx-hook={@hook}
        data-suggestions={@json}
        data-suggest-mode={@mode != "value" && @mode}
        autocomplete="off"
        class={@class}
        {@rest}
      />
      <textarea
        :if={@type == "textarea"}
        id={@id}
        phx-hook={@hook}
        data-suggestions={@json}
        data-suggest-mode={@mode != "value" && @mode}
        autocomplete="off"
        class={@class}
        {@rest}
      >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      <div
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
