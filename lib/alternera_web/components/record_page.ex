defmodule AlterneraWeb.Components.RecordPage do
  @moduledoc """
  The page kit of the context module's record pages: a system, a person, a
  request, an alert. Each has the same shape (crumbs, a title and one
  sentence edited in place, a property strip, tabs, a main column and a
  right rail of cards), drawn with the `alternera-page-*` classes in
  `assets/css/app.css`.

  Text edited in place is a contenteditable element on the `InlineEdit`
  hook (`assets/js/hooks/record_page.js`): on blur it pushes `inline_save`
  with `field` and `value` (plus any `data-value-*`), and the LiveView
  answers with `saved/1`, which shows the page's `saved_mark/1`, or with
  `refused/3`, which puts the old text back. There is no Save button.

  An inline picker (`inline_pick/1`) is a value in a sentence or a property
  that opens a short menu on click; a pick sends `event` with `field` and
  `value`.
  """

  use Phoenix.Component

  alias Phoenix.LiveView
  alias Phoenix.LiveView.JS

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
  A prose section: a heading, an optional prompt, and the text edited in
  place. An empty section shows a dashed box that starts the editing.
  `source` is a line saying where the text came from (a mail, a request).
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

  def prose_section(assigns) do
    assigns = assign(assigns, :blank?, blank?(assigns.value))

    ~H"""
    <h3 id={"#{@id}-heading"}>{@heading}</h3>
    <p :if={@prompt} class="alternera-prose-prompt">{@prompt}</p>
    <%= cond do %>
      <% @editable -> %>
        <button
          :if={@blank?}
          type="button"
          id={"#{@id}-empty"}
          class="alternera-prose-empty"
          data-starts={@id}
        >
          {@empty}<span class="alternera-link-btn">Write it</span>
        </button>
        <div
          id={@id}
          class={["alternera-prose-text alternera-editable", @blank? && "hidden"]}
          phx-hook="InlineEdit"
          phx-update="ignore"
          data-field={@field}
          data-multiline
          data-placeholder={@empty}
          tabindex="0"
          aria-label={"#{@heading}, edited in place"}
          phx-no-format
        >{@value}</div>
      <% @blank? -> %>
        <p id={@id} class="alternera-page-sub">{@empty}</p>
      <% true -> %>
        <div id={@id} class="alternera-prose-text">{@value}</div>
    <% end %>
    <span :if={@drafted} class="alternera-drafted mb-3">Drafted by the assistant</span>
    <span :if={@source} class="alternera-source">{@source}</span>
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
