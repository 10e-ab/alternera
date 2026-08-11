defmodule ReactiveProxyWeb.ProxyMonitor.Shared.RowExpansion do
  @moduledoc """
  Expanded-row state for the monitor tabs, round-tripped through the URL so it
  survives modals, navigation away and back, and reloads.

  Each tab owns a `MapSet` of expanded row ids (strings — they arrive from
  `phx-value-id`) and publishes it under its own param, e.g. `http_expanded`.
  The param carries exactly what is expanded **and on the current page**:
  `prune/2` drops ids that scrolled away, so the URL mirrors the visible table
  and cannot accumulate ids from result sets the user has long left behind.

  Wiring a tab takes four steps:

    1. `maybe_initialize/2`: `assign(:expanded_rows, RowExpansion.parse(assigns[:initial_expanded]))`
    2. Expand/collapse/toggle: after updating `:expanded_rows`, call
       `notify/2` so the parent can patch the URL.
    3. After loading rows: `prune/2` against the loaded ids, then `notify/2`.
       This is what keeps a filter change or a page turn from leaving stale ids
       behind.
    4. The parent template passes `initial_expanded={Map.get(@url_params, "<key>_expanded", "")}`.

  The parent handles `{tab, {:expansion_changed, params}}` with a plain merge.
  Expansion must NOT travel as `{:url_params_changed, ...}`: that handler strips
  every filter key the tab owns unless the message repeats it, so a partial map
  would silently wipe the tab's filters out of the URL.
  """

  # URL-length guard: ids beyond this are kept in the tab's assigns but not
  # written to the URL, so a remount restores at most this many expansions.
  @max_ids 50

  @doc "Parses a comma-separated param value into a MapSet of row ids."
  def parse(nil), do: MapSet.new()
  def parse(""), do: MapSet.new()

  def parse(value) when is_binary(value) do
    value |> String.split(",", trim: true) |> MapSet.new()
  end

  def parse(_value), do: MapSet.new()

  @doc """
  Renders the expanded set as a param value. Returns `""` when empty — the
  monitor's URI builder drops empty values, which removes the param.
  """
  def to_param(set) do
    if MapSet.size(set) == 0 do
      ""
    else
      set |> Enum.sort() |> Enum.take(@max_ids) |> Enum.join(",")
    end
  end

  @doc """
  Keeps only ids present in the freshly loaded rows. `loaded_ids` may be any
  enumerable of ids; they are compared as strings.
  """
  def prune(set, loaded_ids) do
    loaded = MapSet.new(loaded_ids, &to_string/1)
    MapSet.intersection(set, loaded)
  end

  @doc """
  Tells the parent to patch the URL with this tab's expanded ids. `key` is the
  param name, e.g. `"ssl_errors_expanded"`.
  """
  def notify(key, set) do
    send(self(), {:row_expansion, {:expansion_changed, %{key => to_param(set)}}})
    :ok
  end
end
