defmodule AlterneraProxyWeb.Components.SearchTiming do
  @moduledoc """
  Wall-clock timing badge for the search page status line.

  Shows how long the results query took and, separately, how long the
  timeline/stats took — the two run one after the other (results first),
  so each figure is the time the user actually waited for that part.
  """

  use Phoenix.Component
  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]

  attr :id, :string, required: true
  attr :search_elapsed_ms, :integer, default: nil
  attr :search_loading, :boolean, default: false
  attr :timeline_elapsed_ms, :integer, default: nil
  attr :timeline_loading, :boolean, default: false
  attr :timeline_pending, :boolean, default: false
  attr :class, :string, default: ""

  def search_timing(assigns) do
    ~H"""
    <span
      :if={@search_elapsed_ms || @timeline_loading || @timeline_elapsed_ms}
      id={@id}
      class={["inline-flex items-center gap-2 text-xs text-gray-600 dark:text-gray-300", @class]}
    >
      <span :if={@search_elapsed_ms} title="Time to load the results table">
        <.icon name="hero-bolt" class="w-3 h-3 inline-block mr-0.5" />
        search {format_elapsed(@search_elapsed_ms)}<span :if={@search_loading}> so far</span>
      </span>
      <span :if={@timeline_loading or @timeline_elapsed_ms} title="Time to compute the timeline/stats">
        <.icon name="hero-chart-bar" class="w-3 h-3 inline-block mr-0.5" />
        <%= cond do %>
          <% @timeline_pending -> %>
            stats waiting for results…
          <% @timeline_loading -> %>
            stats running…
          <% true -> %>
            stats {format_elapsed(@timeline_elapsed_ms)}
        <% end %>
      </span>
    </span>
    """
  end

  @doc """
  Formats a millisecond duration compactly: `850ms`, `1.23s`, `5.00s`, `1m 05s`.

  Seconds always carry two decimals (`float_to_binary/2` rather than
  `Float.round/2`, which would render an exact second as `5.0s`): the badge
  ticks live while a chunked scan runs, and a fixed width keeps it from
  jittering as the value crosses a whole second.
  """
  def format_elapsed(nil), do: ""
  def format_elapsed(ms) when ms < 1_000, do: "#{ms}ms"

  def format_elapsed(ms) when ms < 60_000 do
    :erlang.float_to_binary(ms / 1_000, decimals: 2) <> "s"
  end

  def format_elapsed(ms) do
    minutes = div(ms, 60_000)
    seconds = div(rem(ms, 60_000), 1_000)
    "#{minutes}m #{String.pad_leading(Integer.to_string(seconds), 2, "0")}s"
  end
end
