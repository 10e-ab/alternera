defmodule AlterneraWeb.Search.Summary do
  @moduledoc """
  A search in a few words, from its filters or from the query of its
  address: what a search in a Workbench tab (`AlterneraWeb.SearchTabLive`)
  shows above its results in place of the filter form (`chips/5`), and what
  the tab is called (`title/1`).
  """

  require Logger

  alias Alternera.Search.QueryEncoder
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.Search.Targets
  alias Plug.Conn.Query

  # Filters that only say when; they are one chip, and no part of the name.
  @time_keys ~w(time_range time_at date_from date_to)

  # Parameters of one visit rather than of the search: whose tenant, a link to
  # one row, whether to run. A tab's key and Show on Search page leave them
  # out. Which rows and groups are open stays in, as in the page's address.
  @visit_keys ~w(tenant_id run exchange_id pipeline_executions search_filters_collapsed)

  @labels %{
    "url" => "URL",
    "id" => "ID",
    "methods" => "Method",
    "query_params" => "Query params",
    "protocol" => "Protocol (server)",
    "client_protocol" => "Client protocol",
    "response_time_min" => "Min time (ms)",
    "response_time_max" => "Max time (ms)",
    "request_body_size" => "Request size",
    "response_body_size" => "Response size",
    "connection_id" => "Connection ID",
    "inbound_connection_id" => "Inbound connection ID",
    "session_id" => "Session ID",
    "pipeline_id" => "Pipeline ID",
    "exchange" => "Exchange ID",
    "min_time" => "Processing ≥ (ms)",
    "payload_size" => "Size"
  }

  # Named first in a title: "5xx orders", not "orders 5xx".
  @first_in_title ~w(status outcome methods method)
  @max_title 40

  @doc "The query of a search's address without what belongs to one visit."
  @spec kept_query(String.t() | nil) :: String.t()
  def kept_query(query),
    do: query |> decode() |> Map.drop(@visit_keys) |> Query.encode()

  @doc "A query as parameters; one that does not decode has none."
  @spec decode(String.t() | nil) :: map()
  def decode(query) do
    Query.decode(query || "")
  rescue
    error in Plug.Conn.InvalidQueryError ->
      Logger.warning("[Search] Ignoring a query that does not decode: #{inspect(error)}")
      %{}
  end

  @doc "`Search · HTTP`: the kind of traffic searched."
  @spec heading(String.t()) :: String.t()
  def heading(query), do: "Search · " <> target(decode(query)).label()

  @doc "`Search · 5xx orders`: the filters' values, or the kind of traffic without any."
  @spec title(String.t()) :: String.t()
  def title(query) do
    params = decode(query)
    target = target(params)

    name =
      if params["search_tab"] == "advanced" and conditions(params) > 0 do
        "#{target.label()}, advanced"
      else
        case target |> set_filters(params) |> Enum.map_join(" ", &elem(&1, 1)) do
          "" -> target.label()
          values -> shorten(values)
        end
      end

    "Search · " <> name
  end

  @doc "One short text per filter set, the time range last."
  @spec chips(module(), map(), String.t(), map(), String.t()) :: [String.t()]
  def chips(target, filters, mode, query_structure, timezone) do
    set =
      if mode == "advanced" do
        case count_conditions(query_structure) do
          0 -> []
          1 -> ["1 condition"]
          count -> ["#{count} conditions"]
        end
      else
        for {key, value} <- set_filters(target, filters), do: "#{label(key)}: #{value}"
      end

    set ++ List.wrap(range(filters, timezone))
  end

  @doc "When the search ran: the time, with the date once it is another day."
  @spec searched_at(DateTime.t(), String.t()) :: String.t()
  def searched_at(%DateTime{} = at, timezone) do
    local = shift(at, timezone)
    today = shift(DateTime.utc_now(), timezone)

    if DateTime.to_date(local) == DateTime.to_date(today),
      do: Calendar.strftime(local, "%H:%M"),
      else: Calendar.strftime(local, "%Y-%m-%d %H:%M")
  end

  defp shift(at, timezone) do
    case DateTime.shift_zone(at, timezone) do
      {:ok, local} -> local
      {:error, _unknown_zone} -> at
    end
  end

  # A type nobody knows is `Targets.resolve/1`'s to log, on the search itself.
  defp target(params) do
    case Targets.fetch(params["search_type"]) do
      {:ok, target} -> target
      :error -> Targets.default()
    end
  end

  defp set_filters(target, filters) do
    (target.filter_keys() -- @time_keys)
    |> Enum.flat_map(fn key ->
      case value(filters[key]) do
        "" -> []
        value -> [{key, value}]
      end
    end)
    |> Enum.sort_by(fn {key, _value} -> key not in @first_in_title end)
  end

  defp value(list) when is_list(list), do: Enum.join(list, ", ")
  defp value(text) when is_binary(text), do: String.trim(text)
  defp value(_none), do: ""

  defp label(key), do: Map.get_lazy(@labels, key, fn -> Phoenix.Naming.humanize(key) end)

  defp range(%{"time_range" => "custom"} = filters, _timezone) do
    [from, to] =
      for key <- ~w(date_from date_to), do: String.replace(filters[key] || "…", "T", " ")

    "#{from} – #{to}"
  end

  defp range(%{"time_range" => range} = filters, timezone) when range not in [nil, ""] do
    value = Periods.range_value(range)

    case Periods.anchor(range, filters["time_at"], timezone) do
      nil ->
        Enum.find_value(FilterHelpers.time_range_options(), range, fn {label, option} ->
          option == range && label
        end)

      anchor ->
        value |> Periods.labels(anchor, timezone) |> List.last() || range
    end
  end

  defp range(_filters, _timezone), do: nil

  defp conditions(%{"advanced_query" => encoded}) when is_binary(encoded) do
    case QueryEncoder.decode(encoded) do
      {:ok, query} -> count_conditions(query)
      _unreadable -> 0
    end
  end

  defp conditions(_params), do: 0

  defp count_conditions(%{} = query) do
    length(Map.get(query, "conditions", [])) +
      (query |> Map.get("groups", []) |> Enum.sum_by(&count_conditions/1))
  end

  defp count_conditions(_none), do: 0

  defp shorten(text) do
    if String.length(text) > @max_title,
      do: String.slice(text, 0, @max_title - 1) <> "…",
      else: text
  end
end
