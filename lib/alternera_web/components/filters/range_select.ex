defmodule AlterneraWeb.Filters.RangeSelect do
  @moduledoc """
  A time-range select with its ‹ ›: the one control every page's time range
  is, so a change to how it works is made here once.

  The arrows step to the window before or after — see
  `AlterneraWeb.Periods`. An earlier window is kept as an anchor and
  named by the select through an option of its own, kept out of the list
  (`hidden`), whose value is `""`: the list still offers Today, This week and
  the rest to go back to. A change handler therefore reads `""` as "keep the
  range and its anchor", and any other value as a range picked, which leaves
  the anchor. The `FitPeriodLabel` hook names the window as fully as the
  select has room for.

      <.range_select
        id="time-range-filter"
        name="time_range"
        range={@time_range}
        anchor={@time_anchor}
        date_from={@date_from}
        date_to={@date_to}
        timezone={@timezone}
        phx-change="change_time_range"
        phx-target={@myself}
      />

  `compact` renders the small select a collapsed filter panel shows, without
  a label. It is wide enough for an earlier window's timestamps ("28 Sep
  16:33 – 29 Sep 16:33"); sized to its options alone, it fit only the dates.
  The arrows send `step_event` with `dir` "-1" or "1" to `step_target`, the
  page's LiveView when that is `nil`.
  """
  use Phoenix.Component

  import AlterneraWeb.CoreComponents, only: [icon: 1]
  import AlterneraWeb.Filters.FilterField, only: [active?: 2]

  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit

  attr :id, :string, required: true, doc: "DOM id of the select; the label hook needs one"
  attr :name, :string, required: true
  attr :range, :any, required: true, doc: "Minutes, :today/:week/:month, :custom, or as a string"

  attr :anchor, :any,
    default: nil,
    doc: "The earlier window on show, see `Periods`; also as its URL string"

  attr :date_from, :string, default: nil
  attr :date_to, :string, default: nil
  attr :timezone, :string, default: nil
  attr :label, :string, default: "Time Range"
  attr :default, :string, default: "60", doc: "The range that does not highlight the label"
  attr :compact, :boolean, default: false
  attr :options, :list, default: nil, doc: "Defaults to `FilterHelpers.time_range_options/0`"

  attr :limit, :integer,
    default: nil,
    doc: "The longest range in minutes (Live's `RangeLimit`): longer ones stay in the list, off"

  attr :step_event, :string, default: "step_range"
  attr :step_target, :any, default: nil
  attr :class, :string, default: ""
  attr :rest, :global, doc: "On the select: phx-change, phx-target and the like"

  def range_select(assigns) do
    assigns = assigns |> normalize_anchor() |> assign_labels()

    ~H"""
    <div class={[!@compact && "alternera-filter-range", @class]}>
      <label
        :if={!@compact}
        for={@id}
        class={[
          "block text-sm font-medium mb-2",
          if(@anchor || active?(to_string(@range), @default),
            do: "text-amber-700 dark:text-amber-400",
            else: "text-gray-700 dark:text-gray-300"
          )
        ]}
      >
        {@label}
      </label>
      <div class="flex items-stretch gap-1">
        <select
          id={@id}
          name={@name}
          aria-label={@compact && @label}
          title={List.first(@labels)}
          phx-hook="FitPeriodLabel"
          class={
            if @compact,
              do: "alternera-input-xs w-52 min-w-0 pl-2 pr-1 cursor-pointer",
              else: "alternera-input flex-1 min-w-0 h-[38px] pl-3 pr-1 text-sm"
          }
          {@rest}
        >
          <option
            :if={@anchor}
            value=""
            selected
            hidden
            data-labels={Jason.encode!(@labels)}
          >
            {List.last(@labels)}
          </option>
          <option
            :for={{label, value} <- @options || FilterHelpers.time_range_options()}
            value={value}
            selected={is_nil(@anchor) and to_string(@range) == value}
            disabled={too_long?(value, @limit)}
          >
            {if too_long?(value, @limit),
              do: "#{label} (max #{RangeLimit.label(@limit)})",
              else: label}
          </option>
        </select>
        <div class={[
          "flex shrink-0 rounded-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-700 overflow-hidden",
          if(@compact, do: "h-[26px]", else: "h-[38px]")
        ]}>
          <button
            type="button"
            phx-click={@step_event}
            phx-value-dir="-1"
            phx-target={@step_target}
            title="Previous period"
            aria-label="Previous period"
            class="flex items-center px-1 text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-600 hover:text-gray-700 dark:hover:text-gray-200 cursor-pointer"
          >
            <.icon name="hero-chevron-left" class="w-4 h-4" />
          </button>
          <button
            type="button"
            phx-click={@step_event}
            phx-value-dir="1"
            phx-target={@step_target}
            title="Next period"
            aria-label="Next period"
            disabled={
              !Periods.forward?(range_value(@range), @anchor, @date_from, @date_to, @timezone)
            }
            class="flex items-center px-1 border-l border-gray-300 dark:border-gray-600 text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-600 hover:text-gray-700 dark:hover:text-gray-200 cursor-pointer disabled:opacity-30 disabled:cursor-default disabled:hover:bg-transparent"
          >
            <.icon name="hero-chevron-right" class="w-4 h-4" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp range_value(range), do: Periods.range_value(range)

  defp too_long?(_value, nil), do: false
  defp too_long?(value, limit), do: not RangeLimit.fits?(range_value(value), limit)

  # One a form or URL carries as a string, named for the range.
  defp normalize_anchor(%{anchor: anchor, range: range, timezone: timezone} = assigns)
       when is_binary(anchor),
       do: assign(assigns, :anchor, Periods.anchor(range, anchor, timezone))

  defp normalize_anchor(assigns), do: assigns

  # Every name for the window on show, longest first (`Periods.labels/3`):
  # the tooltip takes the first, the option the last until the hook fits one.
  defp assign_labels(%{range: range, anchor: anchor, timezone: timezone} = assigns),
    do: assign(assigns, :labels, Periods.labels(range_value(range), anchor, timezone))
end
