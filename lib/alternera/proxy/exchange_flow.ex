defmodule Alternera.Proxy.ExchangeFlow do
  @moduledoc """
  One inbound request and the backend calls made for it, as recorded: what a
  migration compares between the old integration and the new one.

  ## What belongs together

  The exchanges that share the inbound request's correlation id
  (`Proxy.CorrelationHeader`); when it has none, or no backend call shares
  it, the exchanges of its trace (`Proxy.TraceContext`), which is how a
  pipeline's own calls and an integration that hands on `traceparent` are
  found. `linked_by` says which of the two it was. The calls the inbound
  request's own pipelines made are in the flow either way: the recording says
  who made them.

  ## Own calls and nested ones

  An integration may call another API that is recorded too, whose own backend
  calls then carry the same value. A policy in the integration platform can
  number the calls (`alternera-migration-seq`: `1`, `2`, and `2.1` for the
  first call made while serving call `2`), and the dots tell them apart:

    * `calls` — the exchanges the inbound request's own integration made,
      ordered by number, those without one after them by time;
    * `nested` — the calls with a dotted number, a pipeline's calls made by
      another exchange than the inbound one, and the arrivals of numbered
      calls at another reverse site (the far end of a call that is in
      `calls`; when the call itself was not recorded on its way out, its
      arrival stands in for it there).

  Without numbers every backend call is an own call. The flow of an exchange
  that is itself numbered call `2` is made of the calls under it: `2.1` and
  `2.2` are its own.

  ## Whether it can be compared

    * `ambiguous?` — more than one inbound request that is not itself a
      numbered call shares the value (`inbounds`), so which one a call
      belongs to cannot be told. The flow is never guessed at.
    * `complete?` — the inbound request is answered and nothing of the flow
      has moved for 30 seconds (`quiet_seconds/0`): an integration may call
      a backend after it has answered. False while the read hit its limit
      (`more?`). An exchange has a row once it has ended, so a call that is
      still running is not seen: one that starts after the answer and takes
      longer than the quiet time is missed. Give a longer `:quiet_seconds`
      for an integration that makes such calls.

  Reads are bounded to 60 minutes either side of the inbound request, as a
  trace's are (`ExchangeTrace.window/1`), run as the system actor in the
  tenant, and log what fails.
  """

  require Logger
  require Ash.Query

  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ExchangeTrace
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TraceContext
  alias Alternera.SystemActor

  @sequence_header "alternera-migration-seq"

  # How long a flow must have been still to count as complete.
  @quiet_seconds 30

  # The most exchanges read for one flow.
  @limit 500

  @enforce_keys [:inbound, :linked_by]
  defstruct [
    :inbound,
    :linked_by,
    calls: [],
    nested: [],
    inbounds: [],
    ambiguous?: false,
    complete?: false,
    more?: false
  ]

  @type t :: %__MODULE__{
          inbound: HttpExchange.t(),
          linked_by: :correlation | :trace,
          calls: [HttpExchange.t()],
          nested: [HttpExchange.t()],
          inbounds: [HttpExchange.t()],
          ambiguous?: boolean(),
          complete?: boolean(),
          more?: boolean()
        }

  @doc "The request header a call's number is read from, lower case."
  @spec sequence_header() :: String.t()
  def sequence_header, do: @sequence_header

  @doc "How many seconds a flow must have been still to be complete."
  @spec quiet_seconds() :: pos_integer()
  def quiet_seconds, do: @quiet_seconds

  @doc """
  The flow of `inbound`, a recorded exchange read whole. `opts`:

    * `:now` — the time `complete?` is judged at (default: now);
    * `:quiet_seconds` — how long the flow must have been still to be
      complete (default `quiet_seconds/0`);
    * `:limit` — the most exchanges read (default #{@limit}).
  """
  @spec fetch(HttpExchange.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def fetch(%HttpExchange{} = inbound, opts \\ []) do
    limit = Keyword.get(opts, :limit, @limit)

    with {:ok, window} <- window(inbound),
         {:ok, linked_by, rows, more?} <- linked(inbound, window, limit) do
      now = Keyword.get(opts, :now) || DateTime.utc_now()
      quiet = Keyword.get(opts, :quiet_seconds, @quiet_seconds)

      {:ok,
       build(inbound, rows, linked_by: linked_by, more?: more?, now: now, quiet_seconds: quiet)}
    end
  end

  @doc """
  The flow of `inbound` among `rows`, the exchanges linked to it (whether or
  not `inbound` is one of them). Pure: `fetch/2` reads the rows.
  """
  @spec build(map(), [map()], keyword()) :: t()
  def build(inbound, rows, opts) do
    more? = Keyword.get(opts, :more?, false)
    prefix = sequence(inbound) || []

    numbered =
      rows
      |> Enum.reject(&(&1.id == inbound.id))
      |> Enum.map(&{&1, sequence(&1)})
      |> Enum.filter(fn {row, seq} ->
        not copy?(row, inbound) and
          (row.parent_exchange_id == inbound.id or under?(seq, prefix))
      end)

    {arrivals, sent} = Enum.split_with(numbered, fn {row, _seq} -> inbound?(row) end)

    # The call that `inbound` is the arrival of, recorded on its way out, is
    # its caller's: it has `inbound`'s number, or started before it (ids are
    # in the order of time), as no call made for `inbound` can have.
    sent =
      Enum.reject(sent, fn {row, seq} ->
        row.id < inbound.id or (prefix != [] and seq == prefix)
      end)

    # Requests of their own that carry the value: what is not a numbered
    # call when `inbound` is not one, and what has its very number when it is.
    {others, called} = Enum.split_with(arrivals, fn {_row, seq} -> (seq || []) == prefix end)

    sent_numbers = for {_row, seq} <- sent, seq != nil, into: MapSet.new(), do: seq
    {far_ends, unsent} = Enum.split_with(called, fn {_row, seq} -> seq in sent_numbers end)

    {nested, own} =
      Enum.split_with(sent ++ unsent, fn {row, seq} -> nested?(row, seq, inbound, prefix) end)

    %__MODULE__{
      inbound: inbound,
      linked_by: Keyword.fetch!(opts, :linked_by),
      calls: in_order(own),
      nested: in_order(nested ++ far_ends),
      inbounds: Enum.sort_by([inbound | rows(others)], & &1.id),
      ambiguous?: others != [],
      more?: more?,
      complete?:
        not more? and
          still?(
            [inbound | rows],
            Keyword.fetch!(opts, :now),
            Keyword.get(opts, :quiet_seconds, @quiet_seconds)
          )
    }
  end

  @doc """
  The call's number as a list of integers (`"2.1"` is `[2, 1]`), or nil when
  the request has none, more than one, or one that is not numbers and dots.
  """
  @spec sequence(map()) :: [non_neg_integer()] | nil
  def sequence(%{request_headers: headers}) when is_map(headers) do
    values = for {name, value} <- headers, HeaderUtils.lower?(name, @sequence_header), do: value

    case values do
      [value] when is_binary(value) -> parse_sequence(HeaderUtils.trim(value))
      _none_or_several -> nil
    end
  end

  def sequence(_row), do: nil

  defp parse_sequence(value) do
    if Regex.match?(~r/\A\d{1,9}(\.\d{1,9})*\z/, value),
      do: value |> String.split(".") |> Enum.map(&String.to_integer/1)
  end

  defp rows(numbered), do: Enum.map(numbered, fn {row, _seq} -> row end)

  # A request that arrived at a reverse site and that no pipeline of ours made.
  defp inbound?(row), do: row.direction == :reverse and is_nil(row.parent_exchange_id)

  # The request sent once more to the platform a pipeline took over from
  # (`Testing.OldPlatform`): not a call made for it.
  defp copy?(row, inbound) do
    row.parent_exchange_id == inbound.id and row.direction == :reverse and
      row.method == inbound.method and row.url == inbound.url
  end

  # Whether a row belongs to what `inbound` caused, by its number: every row
  # when `inbound` has none, else those numbered under it (and one with its
  # own number, which makes the flow ambiguous).
  defp under?(_seq, []), do: true
  defp under?(nil, _prefix), do: false
  defp under?(seq, prefix), do: List.starts_with?(seq, prefix)

  # A pipeline's call names the exchange that made it, which settles it
  # without a number.
  defp nested?(%{parent_exchange_id: parent}, _seq, inbound, _prefix) when is_binary(parent),
    do: parent != inbound.id

  defp nested?(_row, seq, _inbound, prefix),
    do: is_list(seq) and length(seq) > length(prefix) + 1

  defp in_order(numbered) do
    {with_number, without} = Enum.split_with(numbered, fn {_row, seq} -> is_list(seq) end)

    by_number = Enum.sort_by(with_number, fn {row, seq} -> {seq, row.id} end)
    by_time = Enum.sort_by(without, fn {row, _seq} -> row.id end)

    rows(by_number ++ by_time)
  end

  # Answered, every one of them, and still for `quiet` seconds.
  defp still?(rows, now, quiet) do
    Enum.all?(rows, fn row ->
      ended = row.responded_at
      not is_nil(ended) and DateTime.diff(now, ended, :second) >= quiet
    end)
  end

  # ---- Reads ---------------------------------------------------------------

  defp window(%{id: id}) do
    case ExchangeTrace.window(id) do
      {:ok, window} ->
        {:ok, window}

      :error ->
        Logger.error("Flow read of exchange #{inspect(id)}, which is not a UUIDv7; not read")
        {:error, :invalid_exchange_id}
    end
  end

  defp linked(%{correlation_id: value} = inbound, window, limit) when is_binary(value) do
    query =
      Ash.Query.filter(
        HttpExchange,
        correlation_id == ^value or parent_exchange_id == ^inbound.id
      )

    with {:ok, rows, more?} <- read(query, inbound, window, limit) do
      if Enum.any?(rows, &(&1.id != inbound.id and &1.correlation_id == value)),
        do: {:ok, :correlation, rows, more?},
        else: by_trace(inbound, window, limit)
    end
  end

  defp linked(inbound, window, limit), do: by_trace(inbound, window, limit)

  defp by_trace(inbound, window, limit) do
    trace_id = TraceContext.effective(inbound)
    query = Ash.Query.filter(HttpExchange, trace_id == ^trace_id or id == ^trace_id)

    with {:ok, rows, more?} <- read(query, inbound, window, limit),
         do: {:ok, :trace, rows, more?}
  end

  defp read(query, %{id: id, tenant_id: tenant_id}, {from, to}, limit) do
    query
    |> Ash.Query.filter(tenant_id == ^tenant_id and id >= ^from and id <= ^to)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(limit + 1)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok, Enum.take(rows, limit), length(rows) > limit}

      {:error, error} ->
        Logger.error(
          "Could not read the flow of exchange #{id} of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
