defmodule AlterneraProxyWeb.Workbench.TrafficWindow do
  @moduledoc """
  The time range of an API definition's traffic check
  (`Workbench.ApiDefinitionItem`), picked with the app's range control
  (`Filters.RangeSelect`): a range, the earlier window its ‹ › stepped back
  to, or a custom pair of dates. It starts on the last 7 days.

  `bounds/2` is the window the check reads (`Traffic.samples/4`'s `:since`
  and `:until`), and `phrase/2` names it in the check's summary ("from the
  last 7 days", "from this week", "from 3 Nov 10:00 to 5 Nov 10:00").
  """

  require Logger

  alias AlterneraProxyWeb.Periods
  alias AlterneraProxyWeb.ProxyMonitor.FilterHelpers
  alias AlterneraProxyWeb.ProxyMonitor.Shared.DatetimeHelpers

  # The last 7 days.
  @default_range 10_080

  @type t :: %{
          range: pos_integer() | :today | :week | :month | :custom,
          anchor: DateTime.t() | nil,
          date_from: String.t(),
          date_to: String.t(),
          errors: map()
        }

  @doc "The last 7 days."
  @spec default() :: t()
  def default,
    do: %{range: @default_range, anchor: nil, date_from: "", date_to: "", errors: %{}}

  @doc "The range that does not highlight the control's label."
  @spec default_range() :: String.t()
  def default_range, do: to_string(@default_range)

  @doc """
  A range picked (the select's value): `""` names the earlier window on
  show, which stays; `custom` waits for its dates.
  """
  @spec change_range(t(), String.t()) :: t()
  def change_range(window, ""), do: window
  def change_range(window, "custom"), do: %{window | range: :custom, anchor: nil}

  def change_range(_window, value),
    do: %{default() | range: DatetimeHelpers.parse_time_range(value, @default_range)}

  @doc "The range's ‹ ›: the window before or after (`Periods.step_target/6`)."
  @spec step(t(), String.t(), String.t()) :: t()
  def step(window, dir, timezone) do
    case Periods.step_target(
           window.range,
           window.anchor,
           window.date_from,
           window.date_to,
           timezone,
           dir
         ) do
      {:anchor, anchor} -> %{window | anchor: anchor}
      {:dates, date_from, date_to} -> change_dates(window, date_from, date_to)
      nil -> window
    end
  end

  @doc "A custom range's dates, with their errors."
  @spec change_dates(t(), String.t(), String.t()) :: t()
  def change_dates(window, date_from, date_to) do
    errors = FilterHelpers.validate_date_range_fields(window.errors, date_from, date_to)
    %{window | date_from: date_from, date_to: date_to, errors: errors}
  end

  @doc "Whether the window can be read: a custom one needs valid dates."
  @spec ready?(t()) :: boolean()
  def ready?(%{range: :custom, date_from: from, date_to: to, errors: errors}),
    do: from != "" and to != "" and errors == %{}

  def ready?(_window), do: true

  @doc "The window's first and last moment, read in `timezone`."
  @spec bounds(t(), String.t()) :: {DateTime.t(), DateTime.t()}
  def bounds(window, timezone) do
    DatetimeHelpers.window(
      window.range,
      window.date_from,
      window.date_to,
      timezone,
      nil,
      @default_range,
      window.anchor
    )
  end

  @doc "The window in the check's summary, after \"N requests\"."
  @spec phrase(t(), String.t()) :: String.t()
  def phrase(%{anchor: nil, range: :custom} = window, timezone) do
    {from, to} = bounds(window, timezone)
    "from #{local(from, timezone)} to #{local(to, timezone)}"
  end

  def phrase(%{anchor: nil, range: range}, _timezone) do
    value = to_string(range)

    case List.keyfind(FilterHelpers.time_range_options(), value, 1) do
      {"Last " <> rest, _value} -> "from the last " <> rest
      {label, _value} -> "from " <> String.downcase(label)
      nil -> "from the last #{range} minutes"
    end
  end

  def phrase(window, timezone) do
    case Periods.labels(Periods.range_value(window.range), window.anchor, timezone) do
      [label | _] -> "from " <> label
      [] -> "from the window picked"
    end
  end

  defp local(at, timezone) do
    case DateTime.shift_zone(at, timezone || "UTC") do
      {:ok, local} ->
        Calendar.strftime(local, "%-d %b %H:%M")

      {:error, reason} ->
        Logger.warning(
          "[Workbench.TrafficWindow] time zone #{inspect(timezone)} not read: #{inspect(reason)}"
        )

        Calendar.strftime(at, "%-d %b %H:%M UTC")
    end
  end
end
