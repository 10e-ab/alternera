defmodule AlterneraWeb.Filters.AlterneraFilterPanel do
  @moduledoc """
  The filter card of a list page, and the list line under it.

  The card's first row is always on show: the page's most used fields (the
  inner block), then Clear, Pause and Refresh, in that order and always at
  its right end. At least three filters stand there, the time range not
  counted, before any folds. A page with more fields than fit there puts the rest in
  `<:more>` slots, one per field: they fold under "More filters", and each
  one that is set shows as a chip while they are folded. `collapsed` is
  whether they are folded; the page owns it and flips it on `toggle_event`.

  The folded fields stay in the form, hidden: a page's change handler
  replaces its filters with what the form posts.

  A new row is not a filter: the button that makes one goes in the page's
  header (`AlterneraWeb.Components.ListPage.list_header/1`).

  ## Examples

      <.alternera_filter_panel
        id="systems-filters"
        active_filter_count={@active_filter_count}
        displayed_count={@displayed_count}
        total_count={@total_count}
        item_type="systems"
        clear_event="clear_filters"
        filter_event="filters"
        refresh_event="refresh"
      >
        <.alternera_filter_text_input label="Search" name="filters[find]" value={@find} />
        <:list_right>…the view switch…</:list_right>
      </.alternera_filter_panel>

      # With fields under "More filters"
      <.alternera_filter_panel id="filter-form" collapsed={@filters_collapsed} …>
        <.alternera_filter_text_input label="URL" name="filters[url]" value={@filters["url"]} />
        <:more
          type="select"
          label="Upstream"
          name="filters[upstream]"
          value={@filters["upstream"]}
          options={@upstreams}
        />
      </.alternera_filter_panel>
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]

  import AlterneraWeb.Components.FilterActions,
    only: [clear_filters_button: 1, pause_button: 1, refresh_button: 1]

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.Components.ListPage, only: [list_line: 1]
  import AlterneraWeb.Filters.AlterneraFilterSelect, only: [alternera_filter_select: 1]
  import AlterneraWeb.Filters.AlterneraFilterTextInput, only: [alternera_filter_text_input: 1]
  import AlterneraWeb.Filters.FilterField, only: [active?: 2]

  alias Phoenix.LiveView.JS

  attr :id, :string, required: true, doc: "Unique ID for the filter form"

  attr :collapsed, :boolean,
    default: true,
    doc: "Whether the `more` fields are folded; without `more` it does nothing"

  attr :active_filter_count, :integer,
    default: 0,
    doc: "Number of active filters: Clear is disabled at 0"

  attr :displayed_count, :integer,
    default: nil,
    doc: "Number of items on show; nil leaves the list line to the page (`list_line/1`)"

  attr :total_count, :integer, default: nil, doc: "Total number of items"

  attr :item_type, :string,
    default: "items",
    doc: "Type of items being filtered (e.g., 'tests', 'requests')"

  attr :filter_description, :string,
    default: nil,
    doc: "What the card filters by, as the form's accessible name"

  attr :toggle_event, :string,
    default: "toggle_filters",
    doc: "Event name for folding and unfolding the `more` fields"

  attr :clear_event, :string,
    default: "clear_filters",
    doc: "Event name for clearing all filters"

  attr :filter_event, :string,
    default: "update_filters",
    doc:
      "Event name for filter changes, and for Enter in a field (phx-change and phx-submit; " <>
        "a submit has no `_target`)"

  attr :target, :any,
    default: nil,
    doc: "phx-target for events (e.g., @myself for LiveComponents)"

  attr :class, :string, default: "", doc: "Additional CSS classes for the card"

  attr :palette_section, :string,
    default: "Filters",
    doc: "Section name shown in the Focus/Jump palette for inputs inside this panel"

  attr :paused, :boolean, default: false, doc: "Whether updates are paused"
  attr :pause_event, :string, default: nil, doc: "Event name for toggle pause; nil draws no Pause"
  attr :pause_id, :string, default: nil

  attr :pending_updates, :integer,
    default: 0,
    doc: "Rows that came while paused, named on the list line"

  attr :refresh_event, :string,
    default: nil,
    doc: "Event name for refresh; nil draws no Refresh"

  attr :refresh_id, :string, default: nil
  attr :loading, :boolean, default: false, doc: "Whether data is currently loading"

  attr :filter_errors, :map,
    default: %{},
    doc: "Validation errors: Refresh is disabled while there are any"

  slot :inner_block, required: true, doc: "The fields always on show"

  slot :more,
    doc: "One field under More filters. The panel draws it; an inner block is drawn instead" do
    attr :label, :string, required: true, doc: "the field's label, repeated on its chip"
    attr :name, :string, required: true, doc: "the control's name, which the chip's × clears"
    attr :value, :any, doc: "what is set: a string or, for checkboxes, a list"
    attr :type, :string, doc: "text (the default), number or select"
    attr :default, :string, doc: "the value that does not count as set"
    attr :options, :list, doc: "a select's options, which also name the value on the chip"
    attr :placeholder, :string
    attr :min, :string
    attr :error, :string
    attr :id, :string
  end

  slot :hidden_fields, doc: "Hidden inputs the form must carry"
  slot :tabs, doc: "A tab row at the top of the card, when each tab has fields of its own"
  slot :chips, doc: "Chips of filters with no field here (`filter_chip/1`)"
  slot :help, doc: "A help link, before the buttons"
  slot :action, doc: "The page's own buttons, between Clear and Pause"
  slot :notice, doc: "A note between the card and the list line (`scan_cap_note/1`)"
  slot :list_note, doc: "What the list line says after the count"
  slot :list_right, doc: "The list line's right side: the view switch"

  def alternera_filter_panel(assigns) do
    ~H"""
    <div
      id={"#{@id}-card"}
      data-palette-section={@palette_section}
      class={["alternera-card alternera-filter-card", @class]}
    >
      <div :if={@tabs != []} class="alternera-filter-tabs">{render_slot(@tabs)}</div>
      <%!-- A plain <form>, not <.form>: without an action `form/1` renders only
           its attributes, fused into one dynamic that is re-sent whenever
           anything inside the form changes (every filter change, every
           keystroke in a text filter). `phx-submit` too: without it Enter in
           a text field submits the form natively and reloads the page. --%>
      <form
        phx-change={@filter_event}
        phx-submit={@filter_event}
        phx-target={@target}
        id={@id}
        aria-label={@filter_description || "Filter #{@item_type}"}
      >
        {render_slot(@hidden_fields)}
        <div class="alternera-filter-row">
          <div class="alternera-filter-fields">{render_slot(@inner_block)}</div>
          <div data-palette-section="Actions" class="alternera-filter-actions">
            {render_slot(@help)}
            <.clear_filters_button
              disabled={@active_filter_count == 0}
              phx-click={@clear_event}
              phx-target={@target}
            />
            {render_slot(@action)}
            <.pause_button
              :if={@pause_event}
              id={@pause_id}
              paused={@paused}
              phx-click={@pause_event}
              phx-target={@target}
            />
            <.refresh_button
              :if={@refresh_event}
              id={@refresh_id}
              disabled={map_size(@filter_errors) > 0}
              loading={@loading}
              phx-click={@refresh_event}
              phx-target={@target}
            />
          </div>
        </div>

        <div :if={@more != []} class="alternera-filter-more-line">
          <button
            type="button"
            id={"#{@id}-more-toggle"}
            class="alternera-filter-more-toggle"
            aria-expanded={to_string(!@collapsed)}
            aria-controls={"#{@id}-more"}
            phx-click={@toggle_event}
            phx-target={@target}
            data-palette-section="Actions"
            data-palette-expand-filters={@collapsed}
          >
            <.disclosure_chevron open={!@collapsed} size={:sm} /> More filters
            <span class="alternera-filter-more-count">{length(@more)}</span>
          </button>
          <%= if @collapsed do %>
            <.filter_chip
              :for={field <- @more}
              :if={set?(field)}
              id={"#{@id}-chip-#{slug(field.label)}"}
              label={field.label}
              value={shown(field)}
              error={field[:error]}
              on_remove={
                JS.dispatch("alternera:clear-filter", to: "##{@id}", detail: %{name: field.name})
              }
            />
          <% end %>
          {render_slot(@chips)}
        </div>
        <div
          :if={@more != []}
          id={"#{@id}-more"}
          class={["alternera-filter-more", @collapsed && "hidden"]}
        >
          <.more_field :for={field <- @more} field={field} />
        </div>
      </form>
      <div :if={@more == [] and @chips != []} class="alternera-filter-more-line">
        {render_slot(@chips)}
      </div>
    </div>
    {render_slot(@notice)}
    <.list_line
      :if={@displayed_count}
      id={"#{@id}-line"}
      displayed_count={@displayed_count}
      total_count={@total_count}
      item_type={@item_type}
      loading={@loading}
      pending={if @paused, do: @pending_updates, else: 0}
    >
      <:note>{render_slot(@list_note)}</:note>
      <:right :if={@list_right != []}>{render_slot(@list_right)}</:right>
    </.list_line>
    """
  end

  attr :field, :map, required: true

  defp more_field(assigns) do
    ~H"""
    <%= cond do %>
      <% @field.inner_block -> %>
        {render_slot(@field)}
      <% @field[:type] == "select" -> %>
        <.alternera_filter_select
          label={@field.label}
          name={@field.name}
          value={@field[:value]}
          default={@field[:default] || ""}
          options={@field.options}
          id={@field[:id]}
        />
      <% true -> %>
        <.alternera_filter_text_input
          label={@field.label}
          name={@field.name}
          value={@field[:value]}
          type={@field[:type] || "text"}
          default={@field[:default] || ""}
          placeholder={@field[:placeholder] || ""}
          min={@field[:min]}
          error={@field[:error]}
          id={@field[:id]}
        />
    <% end %>
    """
  end

  @doc """
  A set filter as a chip, with an × that removes it. `patch` makes the × a
  link to the address without the filter, `on_remove` a button.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: nil
  attr :title, :string, default: nil
  attr :mono, :boolean, default: false, doc: "the value is an id"
  attr :error, :string, default: nil
  attr :error_id, :string, default: nil
  attr :remove_id, :string, default: nil
  attr :patch, :string, default: nil
  attr :on_remove, :any, default: nil
  attr :target, :any, default: nil

  def filter_chip(assigns) do
    ~H"""
    <span id={@id} class="alternera-filter-chip" title={@title}>
      <span class="truncate">
        {@label}<span :if={@value}>:</span>
        <span :if={@value} class={@mono && "font-mono"}>{@value}</span>
      </span>
      <span :if={@error} id={@error_id} class="text-red-600 dark:text-red-400">({@error})</span>
      <.link :if={@patch} id={@remove_id} patch={@patch} aria-label={remove_label(@label, @value)}>
        <.icon name="hero-x-mark-mini" class="w-3.5 h-3.5" />
      </.link>
      <button
        :if={is_nil(@patch)}
        type="button"
        id={@remove_id}
        phx-click={@on_remove}
        phx-target={@target}
        aria-label={remove_label(@label, @value)}
      >
        <.icon name="hero-x-mark-mini" class="w-3.5 h-3.5" />
      </button>
    </span>
    """
  end

  defp remove_label(label, nil), do: "Remove the #{label} filter"
  defp remove_label(label, value), do: "Remove the filter #{label}: #{value}"

  defp set?(%{value: list} = field) when is_list(list), do: list != [] or field[:error] != nil
  defp set?(field), do: active?(field[:value], field[:default] || "") or field[:error] != nil

  defp shown(%{value: list}) when is_list(list), do: Enum.join(list, ", ")

  defp shown(field) do
    value = to_string(field[:value])

    Enum.find_value(field[:options] || [], value, fn
      {label, ^value} -> label
      _option -> nil
    end)
  end

  defp slug(label),
    do: label |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
end
