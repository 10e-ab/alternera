defmodule AlterneraWeb.Live.Shared.TraceMembers do
  @moduledoc """
  What the trace modal shows (feature 054,
  `HttpExchangeComponents.trace_modal_body/1`), for the two places that show
  it: the monitor's HTTP tab and the Workbench's trace item
  (`AlterneraWeb.Workbench.TraceItem`).

  The modal is a plain map. `read/3` builds it from one members read
  (`ExchangeTrace.members/3`, within 60 minutes of the exchange it was
  opened from): `trace_hex`, `opened_from`, `count`, and either
  `status: :ok` with `nodes`, `shown`, `more?`, `member_ids`, `expanded` and
  `details`, or `status: :error`. `expand/4` and `collapse/2` open and close
  a member's details in it; the first opening reads the member
  (`ExchangeDetail.load/3`) and keeps it, so opening it again reads nothing.
  Peeking is the caller's: it lives in the process that handles the events.
  """

  require Logger

  alias Alternera.DataMasker
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ExchangeTrace
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TraceContext
  alias Alternera.ScopedEnv
  alias Alternera.Settings
  alias AlterneraWeb.Live.Shared.ExchangeDetail
  alias AlterneraWeb.Live.Shared.ExchangePipelineChanges

  # The columns the trace modal shows.
  @member_columns [
    :id,
    :parent_exchange_id,
    :trace_id,
    :method,
    :url,
    :status_code,
    :response_time_us,
    :requested_at
  ]

  @doc """
  The modal of `exchange`'s trace, which carries `:trace_count` (an
  expanded row's count, or `open/3`'s). `:monitor_trace_limit` exists for
  tests; production uses `ExchangeTrace.limit/0`. The count is the rows read
  when they are all of it, else the given count (at least one more than
  shown). A failed read (`ExchangeTrace.members/3` has logged it) is the
  `:error` state.
  """
  @spec read(map(), String.t()) :: map()
  def read(exchange, tenant_id) do
    limit = ScopedEnv.get(:monitor_trace_limit, ExchangeTrace.limit())
    trace_id = TraceContext.effective(exchange)

    modal = %{
      trace_hex: TraceContext.to_hex(trace_id),
      opened_from: exchange.id,
      # The correlation header's value the members share, or nil.
      correlation_id: Map.get(exchange, :correlation_id),
      correlation_names: correlation_names(exchange),
      count: exchange.trace_count
    }

    case ExchangeTrace.members(tenant_id, trace_id,
           limit: limit,
           select: @member_columns,
           correlation_id: Map.get(exchange, :correlation_id),
           around: exchange.id
         ) do
      {:ok, %{rows: rows, more?: more?}} ->
        shown = length(rows)

        Map.merge(modal, %{
          status: :ok,
          nodes: ExchangeTrace.tree(rows),
          shown: shown,
          more?: more?,
          count: if(more?, do: max(exchange.trace_count, shown + 1), else: shown),
          # The members whose details the modal may open, the open ones, and
          # each one read so far: its exchange, or `:error` while the read
          # that failed is shown (`expand/4`).
          member_ids: MapSet.new(rows, &to_string(&1.id)),
          expanded: MapSet.new(),
          details: %{}
        })

      {:error, _error} ->
        Map.put(modal, :status, :error)
    end
  end

  @doc """
  The modal of the trace of exchange `value` (an id from a URL or a link),
  with no expanded row to start from: the exchange is read first, as
  `user` in `tenant_id`, so one of another tenant, or one they may not
  read, stops there and nothing about it is shown. Its trace is then
  counted, as an expanded row counts it, and read as `read/2` reads it.

  `{:ok, modal}`, or `{:refused, reason}` with `reason` one of `:error`
  (not an id), `{:error, error}` (not readable) and the count of a trace
  of one; the caller logs it.
  """
  @spec open(term(), String.t() | nil, term()) :: {:ok, map()} | {:refused, term()}
  def open(user, tenant_id, value) do
    with {:ok, id} <- Ecto.UUID.cast(value),
         {:ok, exchange} <- Ash.get(HttpExchange, id, actor: user, tenant: tenant_id),
         count when count > 1 <-
           ExchangeTrace.count(tenant_id, TraceContext.effective(exchange),
             around: id,
             correlation_id: exchange.correlation_id
           ) do
      {:ok, read(Map.put(exchange, :trace_count, count), tenant_id)}
    else
      reason -> {:refused, reason}
    end
  end

  # The request headers of `exchange` that hold its correlation id: the one
  # it was read from, which the setting may not name any more.
  defp correlation_names(%{correlation_id: id, request_headers: %{} = headers})
       when is_binary(id) do
    for {name, value} <- headers, is_binary(value), HeaderUtils.trim(value) == id, do: name
  end

  defp correlation_names(_exchange), do: []

  @doc """
  What the button that applies `table_filter/3` says. The members of a trace
  with a correlation id are the trace's exchanges and those that share the
  id, and the table filters on one of the two, so it promises no number.
  """
  @spec table_label(map()) :: String.t()
  def table_label(%{correlation_id: id}) when is_binary(id), do: "Filter the table"
  def table_label(modal), do: "Show all #{modal.count} in the table"

  @doc """
  The monitor filter behind `table_label/1`'s button: the correlation id
  when the exchange the modal was opened from has one, else the trace.
  `viewer` holds `:tenant_id`, `:masking_enabled` and `:mask_headers`; one
  who sees the header the id came from masked gets the trace, since the
  filter's value is in the URL.
  """
  @spec table_filter(map() | nil, String.t(), map()) :: %{String.t() => String.t()}
  def table_filter(modal, trace_id, viewer) do
    masked? = &DataMasker.config_masked_key?(&1, viewer.masking_enabled, viewer.mask_headers)

    case modal do
      %{correlation_id: value, correlation_names: names} when is_binary(value) ->
        current = List.wrap(Settings.get_correlation_header(viewer.tenant_id))

        if Enum.any?(current ++ names, masked?),
          do: %{"trace_id" => TraceContext.to_hex(trace_id)},
          else: %{"correlation_id" => value}

      _no_shared_value ->
        %{"trace_id" => TraceContext.to_hex(trace_id)}
    end
  end

  @doc "Whether `id` is a member of the open, readable trace in `modal`."
  @spec member?(map() | nil, term()) :: boolean()
  def member?(%{status: :ok, member_ids: member_ids}, id) when is_binary(id),
    do: MapSet.member?(member_ids, id)

  def member?(_modal, _id), do: false

  @doc "Whether member `id`'s details are open."
  @spec expanded?(map(), String.t()) :: boolean()
  def expanded?(%{expanded: expanded}, id), do: MapSet.member?(expanded, id)
  def expanded?(_modal, _id), do: false

  @doc """
  Opens member `id`'s details, reading it as `user` in `tenant_id` unless a
  read is kept. `log_prefix` names the caller in the log of a failed read.
  """
  @spec expand(map(), String.t(), {term(), String.t() | nil}, String.t()) :: map()
  def expand(modal, id, {user, tenant_id}, log_prefix) do
    details =
      if Map.has_key?(modal.details, id),
        do: modal.details,
        else: Map.put(modal.details, id, load_member(user, tenant_id, id, log_prefix))

    %{modal | expanded: MapSet.put(modal.expanded, id), details: details}
  end

  @doc """
  Closes member `id`'s details. A failed read is not kept, so the next
  opening reads again; nor is an exchange whose Changes panel was built
  before its pipeline executions were written
  (`ExchangePipelineChanges.provisional?/1`), as with the table's cache.
  """
  @spec collapse(map(), String.t()) :: map()
  def collapse(modal, id) do
    details =
      case Map.fetch(modal.details, id) do
        {:ok, :error} ->
          Map.delete(modal.details, id)

        {:ok, exchange} ->
          if ExchangePipelineChanges.provisional?(exchange),
            do: Map.delete(modal.details, id),
            else: modal.details

        :error ->
          modal.details
      end

    %{modal | expanded: MapSet.delete(modal.expanded, id), details: details}
  end

  defp load_member(user, tenant_id, id, log_prefix) do
    case ExchangeDetail.load(id, user, tenant_id) do
      {:ok, exchange} ->
        exchange

      {:error, error} ->
        Logger.error(
          "[#{log_prefix}] Failed to load trace member #{id} for the trace modal: " <>
            inspect(error)
        )

        :error
    end
  end
end
