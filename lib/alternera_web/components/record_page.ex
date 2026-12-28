defmodule AlterneraWeb.Components.RecordPage do
  @moduledoc """
  The page kit of the context module's record pages: a system, a person, a
  request, an alert. Each has the same shape (crumbs, a title and one
  sentence edited in place, a property strip, tabs, a main column and a
  right rail of cards), drawn with the `alternera-page-*` classes in
  `assets/css/app.css`.

  A one-line text edited in place is a contenteditable element on the
  `InlineEdit` hook (`assets/js/hooks/record_page.js`); a long one
  (`prose_section/1`) is Markdown, shown rendered by
  `AlterneraWeb.Markdown.prose/1` and edited in CodeMirror on the
  `ProseEdit` hook (`assets/js/hooks/prose_edit.js`). Both push
  `inline_save` with `field` and `value` (plus any `data-value-*`) when
  the focus leaves them, and the LiveView answers with `saved/1`, which
  shows the page's `saved_mark/1`, or with `refused/3`, which puts the old
  text back. There is no Save button.

  An inline picker (`inline_pick/1`) is a value in a sentence or a property
  that opens a short menu on click; a pick sends `event` with `field` and
  `value`.
  """

  use Phoenix.Component

  use Phoenix.VerifiedRoutes,
    endpoint: AlterneraWeb.Endpoint,
    router: AlterneraWeb.Router,
    statics: AlterneraWeb.static_paths()

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias AlterneraWeb.UserDocs.Help
  alias Phoenix.LiveView
  alias Phoenix.LiveView.JS

  @doc """
  A card's header: its label, a sentence on what the card holds (with a
  help link when `help` names a topic) and, on the right, its controls.

  A tab's intro and a section's label go here, inside the first card, never
  above it: a line of text above a column's first card starts that column
  lower than the columns beside it. The card holding a head carries no
  padding of its own; the head and the card's body pad themselves.

  The title is drawn as the rail cards' labels are (small, upper case,
  muted), so every card on a record page opens the same way. There is no
  paragraph under it: the help link explains the card, and without one an
  information icon shows `sub` when hovered or focused.
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :sub, :string, default: nil
  attr :help, :atom, default: nil, doc: "a `UserDocs.Help` topic"
  slot :actions

  def card_head(assigns) do
    ~H"""
    <header class="alternera-card-head" id={@id}>
      <h4 class="alternera-card-head-title">
        {@title}
        <AlterneraWeb.Components.HelpLink.help_link :if={@help} topic={@help} />
        <.info_note :if={@sub && !@help} text={@sub} />
      </h4>
      <div :if={@actions != []} class="alternera-card-head-actions">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  An information icon that shows `text` when hovered or focused: a card's
  or section's explaining sentence, kept beside its label instead of as a
  paragraph under it.
  """
  attr :text, :string, required: true

  def info_note(assigns) do
    ~H"""
    <span class="alternera-card-head-info" tabindex="0" role="note" title={@text} aria-label={@text}>
      <.icon name="hero-information-circle" class="h-3.5 w-3.5" />
    </span>
    """
  end

  @doc "Tells the page's saved mark to show \"Saved\"."
  @spec saved(LiveView.Socket.t()) :: LiveView.Socket.t()
  def saved(socket), do: LiveView.push_event(socket, "record-saved", %{})

  @doc "Puts `value` back into the in-place field `field` after a refused save."
  @spec refused(LiveView.Socket.t(), String.t(), String.t() | nil, String.t() | nil) ::
          LiveView.Socket.t()
  def refused(socket, field, value, id \\ nil),
    do: LiveView.push_event(socket, "record-refused", %{field: field, value: value || "", id: id})

  @doc """
  Puts `value` into the in-place field `field` when it changed elsewhere (a
  rename dialog): the element ignores re-renders, so the new text is pushed
  as a refusal's old text is.
  """
  @spec put_text(LiveView.Socket.t(), String.t(), String.t() | nil) :: LiveView.Socket.t()
  def put_text(socket, field, value), do: refused(socket, field, value)

  @doc "The crumbs above a record's title: links, then the record's name in bold."
  attr :items, :list, required: true, doc: "`{label, href}` pairs, the last one's href is ignored"

  def page_crumbs(assigns) do
    assigns = assign(assigns, :last, length(assigns.items) - 1)

    ~H"""
    <nav class="alternera-page-crumbs" aria-label="Breadcrumb">
      <%= for {{label, href}, index} <- Enum.with_index(@items) do %>
        <%= if index == @last do %>
          <b aria-current="page">{label}</b>
        <% else %>
          <.link navigate={href}>{label}</.link>&nbsp;/&nbsp;
        <% end %>
      <% end %>
    </nav>
    """
  end

  @doc """
  A record's title and one sentence. With `editable`, both are edited in
  place (fields `title_field` and `lede_field`).
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :lede, :string, default: nil
  attr :editable, :boolean, default: false
  attr :title_field, :string, default: "name"
  attr :lede_field, :string, default: "description"

  attr :lede_editable, :boolean,
    default: true,
    doc: "false keeps the sentence fixed while the title is edited"

  attr :lede_placeholder, :string, default: "Say in one sentence what this is."
  attr :title_placeholder, :string, default: "Name"
  slot :actions
  slot :help
  slot :lead, doc: "Shown before the title, such as the record's picture."

  def page_titlebar(assigns) do
    ~H"""
    <div class="alternera-page-titlebar">
      <div class={@lead != [] && "alternera-person-head"}>
        {render_slot(@lead)}
        <div>
          <div class="flex items-center gap-2">
            <h1
              :if={@editable}
              id={"#{@id}-title"}
              class="alternera-page-title alternera-editable"
              phx-hook="InlineEdit"
              phx-update="ignore"
              data-field={@title_field}
              data-placeholder={@title_placeholder}
              aria-label={"#{@title_placeholder}, edited in place"}
              phx-no-format
            >{@title}</h1>
            <h1 :if={!@editable} id={"#{@id}-title"} class="alternera-page-title">{@title}</h1>
            {render_slot(@help)}
          </div>
          <p
            :if={@editable and @lede_editable}
            id={"#{@id}-lede"}
            class="alternera-page-lede alternera-editable"
            phx-hook="InlineEdit"
            phx-update="ignore"
            data-field={@lede_field}
            data-placeholder={@lede_placeholder}
            aria-label="One sentence, edited in place"
            phx-no-format
          >{@lede}</p>
          <p
            :if={(!@editable or !@lede_editable) && @lede}
            id={"#{@id}-lede"}
            class="alternera-page-lede"
          >
            {@lede}
          </p>
        </div>
      </div>
      <div class="alternera-page-actions">
        <.saved_mark id={"#{@id}-saved"} />
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  @doc "The \"Saved\" mark that `saved/1` shows for a moment."
  attr :id, :string, required: true

  def saved_mark(assigns) do
    ~H"""
    <span id={@id} class="alternera-saved" phx-hook="SavedMark" role="status" aria-live="polite">
      Saved
    </span>
    """
  end

  @doc """
  A prose section: a heading, an optional prompt, and the text, Markdown
  shown rendered (`AlterneraWeb.Markdown.prose/1`). With `editable` a
  click on it edits it in place (the `ProseEdit` hook, CodeMirror from the
  editor bundle with a toolbar, a plain textarea until that has loaded);
  an empty section shows a dashed box that starts the writing. `source` is
  a line saying where the text came from (a mail, a request).
  """
  attr :id, :string, required: true
  attr :heading, :string, required: true
  attr :field, :string, required: true
  attr :value, :string, default: nil
  attr :editable, :boolean, default: false
  attr :prompt, :string, default: nil
  attr :empty, :string, default: "Nothing written yet."
  attr :source, :string, default: nil
  attr :drafted, :boolean, default: false

  attr :rest, :global,
    include: ~w(data-value-id data-value-kind data-event),
    doc: "`data-value-*` sent with the save, `data-event` in place of `inline_save`"

  def prose_section(assigns) do
    assigns = assign(assigns, :blank?, blank?(assigns.value))

    ~H"""
    <h3 id={"#{@id}-heading"}>{@heading}</h3>
    <p :if={@prompt} class="alternera-prose-prompt">{@prompt}</p>
    <%= cond do %>
      <% @editable -> %>
        <.prose_field
          id={@id}
          field={@field}
          value={@value}
          label={@heading}
          empty={@empty}
          {@rest}
        />
      <% @blank? -> %>
        <p id={@id} class="alternera-page-sub">{@empty}</p>
      <% true -> %>
        <div id={@id} class="alternera-prose-text alternera-md">
          {AlterneraWeb.Markdown.prose(@value)}
        </div>
    <% end %>
    <span :if={@drafted} class="alternera-drafted mb-3">Drafted by the assistant</span>
    <span :if={@source} class="alternera-source">{@source}</span>
    """
  end

  @doc """
  A long text in Markdown edited in place: shown rendered (`shown_class`
  on it), a click on it opens the Markdown editor (the `ProseEdit` hook),
  an empty one shows a dashed box with "Write it".

  Without `name` the text is saved on its own when the focus leaves it,
  as `inline_save` with `field` (`prose_section/1`). With `name` it is a
  field of the form around it: the editor's textarea carries `name` and
  the text, and the form's `phx-change` gets it once, when the editing
  ends, not on every key.

  With `composer` (and `name`) it is the box a note, a question, a comment
  or a reply is written in: the editor is always open, `empty` is its
  placeholder, every change reaches the textarea (and the form's
  `phx-change`, after `debounce`), ⌘↩ sends the form (`send` names its
  button in the hint), and the server empties it after a send with
  `push_event(socket, "prose-reset", %{id: id, value: ""})`.
  """
  attr :id, :string, required: true
  attr :field, :string, default: nil
  attr :name, :string, default: nil, doc: "the form field's name; nil saves in place"
  attr :value, :string, default: nil
  attr :label, :string, required: true
  attr :empty, :string, default: "Nothing written yet."
  attr :shown_class, :string, default: "alternera-prose-text"
  attr :composer, :boolean, default: false, doc: "always open, in a form"
  attr :send, :string, default: nil, doc: "a composer's button, for the ⌘↩ hint"
  attr :debounce, :string, default: nil, doc: "a composer's phx-debounce"

  attr :rest, :global,
    include: ~w(data-value-id data-value-kind data-event),
    doc: "`data-value-*` sent with the save, `data-event` in place of `inline_save`"

  def prose_field(assigns) do
    assigns = assign(assigns, :blank?, blank?(assigns.value) and not assigns.composer)

    ~H"""
    <div
      id={@id}
      class="alternera-prose-field"
      data-composer={@composer}
      phx-hook="ProseEdit"
      data-field={@field}
      data-markdown={@value || ""}
      data-placeholder={@empty}
      data-editor-src={~p"/assets/js/lua_editor.js"}
      aria-label={@label}
      {@rest}
    >
      <button
        :if={@blank?}
        type="button"
        id={"#{@id}-empty"}
        class="alternera-prose-empty"
        data-prose-start
      >
        {@empty}<span class="alternera-link-btn">Write it</span>
      </button>
      <div
        :if={!@blank? and !@composer}
        id={"#{@id}-shown"}
        class={[@shown_class, "alternera-md alternera-md-read"]}
        data-prose-shown
        tabindex="0"
        title="Click to edit"
        aria-label={"#{@label}, click to edit"}
      >
        <%!-- A pen at the top right says the text can be edited; a click
             anywhere on it starts the editing. --%>
        <span class="alternera-md-read-tools">
          <span class="alternera-md-read-pen" aria-hidden="true">
            <.icon name="hero-pencil-square" class="w-4 h-4" />
          </span>
        </span>
        {AlterneraWeb.Markdown.prose(@value)}
      </div>
      <.markdown_editor
        id={"#{@id}-editor"}
        label={@label}
        name={@name}
        value={@value}
        composer={@composer}
        placeholder={if @composer, do: @empty}
        send={@send}
        debounce={@debounce}
      />
    </div>
    """
  end

  # The editor around CodeMirror: its toolbar, the place it is drawn, the
  # plain textarea that stands in until the bundle has loaded (and, with a
  # `name`, is the form's field), the hints and the link popover.
  # `phx-update="ignore"`: the hook owns it.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :name, :string, default: nil
  attr :value, :string, default: nil
  attr :composer, :boolean, default: false
  attr :placeholder, :string, default: nil
  attr :send, :string, default: nil
  attr :debounce, :string, default: nil

  defp markdown_editor(assigns) do
    ~H"""
    <div
      id={@id}
      class="alternera-md-editor"
      data-prose-editor
      data-keeps-mod-k
      phx-update="ignore"
    >
      <div class="alternera-md-toolbar" role="toolbar" aria-label={"Formatting of #{@label}"}>
        <.md_button md="bold" title="Bold (⌘B)"><b>B</b></.md_button>
        <.md_button md="italic" title="Italic (⌘I)"><i class="alternera-md-italic">I</i></.md_button>
        <.md_button md="heading" title="Heading"><b>H</b></.md_button>
        <span class="alternera-md-sep" aria-hidden="true"></span>
        <.md_button md="bullet" title="Bulleted list">
          <.icon name="hero-list-bullet" class="w-4 h-4" />
        </.md_button>
        <.md_button md="ordered" title="Numbered list">
          <.icon name="hero-numbered-list" class="w-4 h-4" />
        </.md_button>
        <.md_button md="quote" title="Quote"><b class="alternera-md-quote">“</b></.md_button>
        <span class="alternera-md-sep" aria-hidden="true"></span>
        <.md_button md="link" title="Link (⌘K)"><.icon name="hero-link" class="w-4 h-4" /></.md_button>
        <.md_button md="code" title="Code (⌘E)">
          <.icon name="hero-code-bracket" class="w-4 h-4" />
        </.md_button>
        <.md_button md="table" title="Table">
          <.icon name="hero-table-cells" class="w-4 h-4" />
        </.md_button>
        <span class="grow"></span>
        <span class="alternera-md-hint">Markdown</span>
        <a
          href={Help.path(:markdown)}
          target="_blank"
          rel="noopener"
          class="alternera-icon-btn"
          title="How to write Markdown, in the user guide (opens a new tab)"
          aria-label="How to write Markdown, in the user guide"
        >
          <.icon name="hero-question-mark-circle" class="w-4 h-4" />
        </a>
      </div>
      <div class="alternera-md-cm" data-prose-cm></div>
      <textarea
        id={"#{@id}-text"}
        class="alternera-md-fallback"
        name={@name}
        data-prose-fallback
        placeholder={@placeholder}
        phx-debounce={@debounce}
        rows={if @composer, do: "3", else: "8"}
        aria-label={@label}
        spellcheck="false"
        phx-no-format
      >{@value}</textarea>
      <div class="alternera-md-foot">
        <span class="alternera-md-keys"><kbd>⌘B</kbd> bold</span>
        <span class="alternera-md-keys"><kbd>⌘I</kbd> italic</span>
        <span class="alternera-md-keys"><kbd>⌘K</kbd> link</span>
        <span class="alternera-md-keys"><kbd>Tab</kbd> indents a list</span>
        <span class="grow"></span>
        <span :if={!@composer}>Saved when you click away · <kbd>Esc</kbd> puts it back</span>
        <span :if={!@composer} class="ml-auto flex gap-1.5">
          <button
            type="button"
            id={"#{@id}-cancel"}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            data-prose-cancel
          >
            Cancel
          </button>
          <button
            type="button"
            id={"#{@id}-done"}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
            data-prose-done
          >
            Done
          </button>
        </span>
        <span :if={@composer && @send}><kbd>⌘↩</kbd> {@send}</span>
      </div>
      <%!-- Shown by the hook in place of the foot when Esc or Cancel would
           throw a changed text away. --%>
      <div
        :if={!@composer}
        class="alternera-md-foot alternera-md-unsaved"
        data-prose-unsaved
        role="group"
        aria-label="Unsaved changes"
      >
        <span class="alternera-md-kept">You have changes that are not saved.</span>
        <span class="alternera-md-outside" role="status">
          Someone else changed this text while you were writing. Save puts yours in its place.
        </span>
        <span class="ml-auto flex gap-1.5">
          <button
            type="button"
            id={"#{@id}-keep"}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            data-prose-keep
          >
            Keep editing
          </button>
          <button
            type="button"
            id={"#{@id}-discard"}
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
            data-prose-discard
          >
            Discard
          </button>
          <button
            type="button"
            id={"#{@id}-save"}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
            data-prose-done
          >
            Save
          </button>
        </span>
      </div>
      <div
        class="alternera-card alternera-md-linkpop"
        data-prose-linkpop
        role="dialog"
        aria-label="Link"
        hidden
      >
        <label for={"#{@id}-link-text"}>Text</label>
        <input id={"#{@id}-link-text"} class="alternera-input-sm w-full mb-2" data-link-text />
        <label for={"#{@id}-link-url"}>Link to</label>
        <input
          id={"#{@id}-link-url"}
          class="alternera-input-sm w-full mb-1"
          data-link-url
          placeholder="https://"
        />
        <p class="alternera-md-linknote">
          A web address, or a page in Alternera such as <code>/systems/…</code>.
        </p>
        <div class="flex justify-end gap-2">
          <button
            type="button"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            data-link-action="cancel"
          >
            Cancel
          </button>
          <button
            type="button"
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
            data-link-action="apply"
          >
            Add link
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :md, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp md_button(assigns) do
    ~H"""
    <button type="button" data-md={@md} title={@title} aria-label={@title} aria-pressed="false">
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc """
  A value in a sentence or a property strip that opens a short menu. A
  pick sends `event` with `field` and `value`. Without `editable` it is
  plain text.
  """
  attr :id, :string, required: true
  attr :field, :string, required: true
  attr :value, :any, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true, doc: "`{value, label}` or `{value, label, hint}`"
  attr :event, :string, default: "pick"
  attr :editable, :boolean, default: true
  attr :strong, :boolean, default: false
  attr :menu_title, :string, default: nil

  def inline_pick(assigns) do
    ~H"""
    <span :if={!@editable} id={@id}>
      <strong :if={@strong}>{@label}</strong><span :if={!@strong}>{@label}</span>
    </span>
    <span :if={@editable} class="alternera-inline-pick" id={@id}>
      <button
        type="button"
        id={"#{@id}-button"}
        aria-haspopup="menu"
        phx-click={JS.toggle_class("hidden", to: "##{@id}-menu")}
      >
        <strong :if={@strong}>{@label}</strong><span :if={!@strong}>{@label}</span>
      </button>
      <div
        id={"#{@id}-menu"}
        class="alternera-pop hidden"
        role="menu"
        phx-click-away={JS.add_class("hidden", to: "##{@id}-menu")}
        phx-window-keydown={JS.add_class("hidden", to: "##{@id}-menu")}
        phx-key="Escape"
      >
        <h5 :if={@menu_title}>{@menu_title}</h5>
        <button
          :for={option <- @options}
          type="button"
          role="menuitem"
          phx-click={JS.add_class("hidden", to: "##{@id}-menu") |> JS.push(@event)}
          phx-value-field={@field}
          value={to_string(elem(option, 0))}
        >
          {elem(option, 1)}<small :if={tuple_size(option) > 2}>{elem(option, 2)}</small>
        </button>
      </div>
    </span>
    """
  end

  @doc "A card of the right rail, with a small uppercase title."
  attr :title, :string, required: true
  attr :id, :string, default: nil
  slot :inner_block, required: true

  def rail_card(assigns) do
    ~H"""
    <div class="alternera-card" id={@id}>
      <h4>{@title}</h4>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc "A small line of values, scaled to its own maximum."
  attr :values, :list, required: true
  attr :class, :string, default: "alternera-spark"

  def spark(assigns) do
    assigns = assign(assigns, :path, line_path(assigns.values, 300, 34, 4))

    ~H"""
    <svg class={@class} viewBox="0 0 300 34" preserveAspectRatio="none" aria-hidden="true">
      <path :if={@path} d={@path} />
    </svg>
    """
  end

  @doc """
  An area chart of values with labels under it, scaled to the maximum, with
  three grid lines.
  """
  attr :id, :string, required: true
  attr :values, :list, required: true
  attr :labels, :list, default: []
  attr :label, :string, required: true

  def area_chart(assigns) do
    values = assigns.values
    line = line_path(values, 800, 170, 12)

    area =
      if line,
        do: line <> " L800 170 L0 170 Z",
        else: nil

    assigns = assign(assigns, line: line, area: area)

    ~H"""
    <div id={@id}>
      <svg
        class="alternera-chart"
        viewBox="0 0 800 170"
        preserveAspectRatio="none"
        role="img"
        aria-label={@label}
      >
        <line class="grid" x1="0" y1="40" x2="800" y2="40" />
        <line class="grid" x1="0" y1="90" x2="800" y2="90" />
        <line class="grid" x1="0" y1="140" x2="800" y2="140" />
        <path :if={@area} class="area" d={@area} />
        <path :if={@line} class="line" d={@line} />
      </svg>
      <div :if={@labels != []} class="alternera-chart-axis" aria-hidden="true">
        <span :for={label <- @labels}>{label}</span>
      </div>
    </div>
    """
  end

  @doc "Initials for an avatar: the first letters of the first two words."
  @spec initials(String.t() | nil) :: String.t()
  def initials(nil), do: "?"

  def initials(name) do
    name
    |> String.split(~r/[\s._@-]+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join(&String.first/1)
    |> String.upcase()
    |> case do
      "" -> "?"
      text -> text
    end
  end

  @doc "A path through `values` across `width` x `height`, `pad` from the top."
  @spec line_path([number()], number(), number(), number()) :: String.t() | nil
  def line_path([], _width, _height, _pad), do: nil

  def line_path([single], width, height, pad), do: line_path([single, single], width, height, pad)

  def line_path(values, width, height, pad) do
    max = Enum.max([1 | values])
    step = width / (length(values) - 1)

    values
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {value, index} ->
      x = Float.round(index * step, 1)
      y = Float.round(height - 2 - (height - 2 - pad) * value / max, 1)
      if index == 0, do: "M#{x} #{y}", else: "L#{x} #{y}"
    end)
  end

  defp blank?(nil), do: true
  defp blank?(text), do: String.trim(text) == ""
end
