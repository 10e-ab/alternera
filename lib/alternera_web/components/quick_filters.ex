defmodule AlterneraWeb.Components.QuickFilters do
  @moduledoc """
  A list's quick filters, as the sidebar shows them under the section's
  lists (after the `<.side_nav>` in `Layouts.app`'s `:sections` slot): each
  one narrows the list on the page to one kind of row and says how many of
  those there are (Pipelines: **Failing**, **Drafts**; Live: **Client
  errors**).

  They are filters of the page that shows, not places to go: a pick sends
  `on_select` (default `show_only`) with the filter's id as `kind`, the one
  in use is marked by `aria-pressed`, and the first is always the whole
  list. A `count` of nil, before it is read, shows none. Folded, a filter is
  its icon, with its label and count as the tooltip.

  ## Example

      <.quick_filters id="pipelines-quick" label="Show" active={to_string(@show_only || :all)}>
        <:filter id="all" label="All pipelines" icon="hero-list-bullet" count={@counts.all} />
        <:filter id="failing" label="Failing" icon="hero-x-circle" tone={:failing} count={@counts.failing} />
      </.quick_filters>

  Ids: the group `<id>`, each filter `<id>-<filter id>`.

  `<.quick_filter_empty>` stands in the list's place when the one in use
  leaves nothing.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.CoreComponents, only: [format_integer: 1]

  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "the group's accessible name"

  attr :active, :string,
    required: true,
    doc: "the id of the filter in use; one of none marks none"

  attr :on_select, :string, default: "show_only", doc: "the event a pick sends"

  slot :filter, required: true do
    attr :id, :string, required: true
    attr :label, :string, required: true
    attr :icon, :string, required: true
    attr :count, :any, doc: "how many rows it leaves; nil while that is not known"

    attr :tone, :atom,
      doc: "the icon's colour: `:failing` (orange), `:updates` (amber) or `:error` (fuchsia)"

    attr :about, :string, doc: "what its tooltip says after the label"
    attr :disabled, :boolean, doc: "it would leave nothing"
  end

  def quick_filters(assigns) do
    ~H"""
    <div
      id={@id}
      role="group"
      aria-label={@label}
      class="alternera-quick-filters"
      data-palette-section="View"
      data-palette-scope={@label}
    >
      <button
        :for={filter <- @filter}
        type="button"
        id={"#{@id}-#{filter.id}"}
        phx-click={@on_select}
        phx-value-kind={filter.id}
        aria-pressed={to_string(filter.id == @active)}
        class="alternera-sidebar-link w-full"
        title={tooltip(filter)}
        disabled={filter[:disabled] == true and filter.id != @active}
      >
        <.icon name={filter.icon} class={["w-[18px] h-[18px] shrink-0", tone_class(filter[:tone])]} />
        <span class="min-w-0 truncate folded:sr-only">{filter.label}</span>
        <span
          :if={filter[:count]}
          class="ml-auto shrink-0 text-xs tabular-nums text-gray-600 dark:text-gray-300 folded:sr-only"
        >
          {format_integer(filter.count)}
        </span>
      </button>
    </div>
    """
  end

  @doc """
  Stands where the list would when the quick filter in use leaves none of
  its rows, with a button back to the whole list (the first filter, `all`).
  """
  attr :id, :string, required: true
  attr :on_select, :string, default: "show_only", doc: "the event of the list's quick filters"
  slot :inner_block, required: true, doc: "what there is none of"

  def quick_filter_empty(assigns) do
    ~H"""
    <div id={@id} class="alternera-prose-empty mb-6" style="max-width:none;cursor:default">
      {render_slot(@inner_block)}
      <button type="button" class="alternera-link-btn" phx-click={@on_select} phx-value-kind="all">Show all</button>
    </div>
    """
  end

  @doc """
  A filter's `about` when its count reads only the newest rows
  (`%{cap_limit: rows}`), nil when it covers the whole time range.
  """
  @spec counted_rows(map() | nil) :: String.t() | nil
  def counted_rows(%{cap_limit: limit}) when is_integer(limit),
    do: "in the newest #{format_integer(limit)} rows"

  def counted_rows(_counts), do: nil

  @doc """
  The one of `kinds` in use, where a quick filter sets filters the page's
  panel has too: `pick.(filters, kind)` gives the filters that choosing
  `kind` leaves, and the one that leaves them as they are is in use. "" when
  the panel holds something no quick filter says.
  """
  @spec in_use(map(), [String.t()], (map(), String.t() -> map())) :: String.t()
  def in_use(filters, kinds, pick), do: Enum.find(kinds, "", &(pick.(filters, &1) == filters))

  defp tooltip(filter) do
    count = if filter[:count], do: "#{filter.label}: #{format_integer(filter.count)}"
    Enum.join([count || filter.label | List.wrap(filter[:about])], ", ")
  end

  defp tone_class(:failing), do: "text-orange-600 dark:text-orange-400"
  defp tone_class(:updates), do: "text-amber-600 dark:text-amber-400"
  defp tone_class(:error), do: "text-fuchsia-600 dark:text-fuchsia-400"
  defp tone_class(nil), do: nil
end
