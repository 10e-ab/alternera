defmodule AlterneraProxyWeb.ProxyMonitor.Shared.RowExpansion do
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

  The URL carries ids in their short form (see
  `AlterneraProxyWeb.Live.Shared.ExpansionIds`); assigns keep the full ids, and
  `prune/2` restores them from the loaded rows.
  """

  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  @doc "Parses a comma-separated param value into a MapSet of row ids."
  defdelegate parse(value), to: ExpansionIds

  @doc """
  Renders the expanded set as a param value, shortening each id. Returns `""`
  when empty — the monitor's URI builder drops empty values, which removes the
  param.
  """
  def to_param(set), do: ExpansionIds.to_param(set)

  @doc """
  Keeps only ids present in the freshly loaded rows, in their full form. Ids
  parsed from the URL arrive shortened, so this is also where they are matched
  back up with the rows they name. `loaded_ids` may be any enumerable of ids;
  they are compared as strings.
  """
  def prune(set, loaded_ids), do: ExpansionIds.resolve(set, loaded_ids)

  @doc """
  Tells the parent to patch the URL with this tab's expanded ids. `key` is the
  param name, e.g. `"ssl_errors_expanded"`.
  """
  def notify(key, set) do
    send(self(), {:row_expansion, {:expansion_changed, %{key => to_param(set)}}})
    :ok
  end
end
