defmodule Alternera.Testing.FlowBatch do
  @moduledoc """
  Runs many recorded requests through one pipeline (`Testing.FlowRun`) and adds
  up what differs, so that a difference many requests share is one finding.

  `requests/3` picks the requests: the newest that came in at the host of a
  given one, through a reverse site, from 30 days before it until those whose
  backend calls may still arrive, and that the pipeline's conditions match.
  The host is taken from a recorded request because the pipeline usually has
  another one. `run/4` runs them, a few at a time, and `add_up/1` groups the
  results.

  Nothing is stored and nothing is sent. The exchanges are read one by one as
  their turn comes, and only what the caller's `summarise` makes of a run is
  kept.
  """

  require Ash.Expr
  require Ash.Query
  require Logger

  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.ExchangeFlow
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Testing.FlowRun

  # Runs at once. A run is CPU work and a few reads, and the proxy's own traffic
  # shares the machine.
  @concurrency 4

  # The most requests looked at to find the ones that match.
  @scan_max 2_000
  @page 50

  # How long before the given request the read goes back. A read of the
  # exchanges needs a time range.
  @days_back 30

  @typedoc """
  One thing found in a run. `key` is the same for the same finding in another
  run; `outcome` is `:different`, `:failed`, `:not_compared` or `:ignored`. The
  rest is the caller's.
  """
  @type finding :: %{
          required(:key) => String.t(),
          required(:outcome) => atom(),
          optional(atom()) => term()
        }

  @typedoc "One request's result. `reason` is `FlowRun.run/4`'s when it was not run."
  @type result :: %{
          id: String.t(),
          request: term(),
          outcome: :same | :different | :not_compared,
          reason: term(),
          findings: [finding()]
        }

  @type summary :: %{
          total: non_neg_integer(),
          counts: %{(:same | :different | :not_compared) => pos_integer()},
          findings: [map()],
          ignored: non_neg_integer(),
          requests: [map()]
        }

  @doc """
  The ids of the newest requests at the host of `like` that match `pipeline`,
  newest first. Options: `:actor` and `:limit` (both required). `scanned` is how
  many were looked at, and `more?` says older ones were left unread before
  `:limit` was reached.
  """
  @spec requests(HttpExchange.t(), map(), keyword()) ::
          {:ok, %{ids: [String.t()], scanned: non_neg_integer(), more?: boolean()}}
          | {:error, term()}
  def requests(%HttpExchange{} = like, pipeline, opts) do
    case origin(like.url) do
      nil ->
        {:error, :no_host}

      origin ->
        since = DateTime.add(like.requested_at, -@days_back, :day)
        scan({like.tenant_id, at_origin(origin), since}, pipeline, opts)
    end
  end

  @doc """
  The ids of the newest requests that came in through the reverse site
  `site_id` and match the conditions of `owner` (a map with `tenant_id` and
  `conditions`), as `requests/3` answers them, of the last #{@days_back} days.
  With `:only`, a function of an exchange, just those it is true for.
  """
  @spec requests_of_site(String.t(), map(), keyword()) ::
          {:ok, %{ids: [String.t()], scanned: non_neg_integer(), more?: boolean()}}
          | {:error, term()}
  def requests_of_site(site_id, %{tenant_id: tenant_id} = owner, opts) do
    since = DateTime.add(DateTime.utc_now(), -@days_back, :day)
    scan({tenant_id, Ash.Expr.expr(reverse_site_id == ^site_id), since}, owner, opts)
  end

  defp scan({tenant_id, which, since}, owner, opts) do
    # A flow is not compared before it has been still this long, and on a
    # busy host the newest requests would all be such.
    quiet = ExchangeFlow.quiet_seconds()
    before = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -quiet, :second))
    scan({tenant_id, which, UUIDv7.from_datetime(since)}, owner, opts, before, [], 0)
  end

  @doc "The scheme, host and port of a recorded URL, as it is written there."
  @spec origin(String.t() | nil) :: String.t() | nil
  def origin(url) do
    case Regex.run(~r{\A[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]+}, url || "") do
      [origin] -> origin
      nil -> nil
    end
  end

  # How the origin may be written in a recorded URL: the HTTP/1.1 door records
  # the port, the HTTP/2 door what the client sent, and the host is in the
  # client's case.
  defp spellings(origin) do
    origin = String.downcase(origin)
    %{scheme: scheme, port: port} = URI.parse(origin)

    if is_integer(port) and port == URI.default_port(scheme) do
      bare = String.replace_suffix(origin, ":#{port}", "")
      {bare <> "/", "#{bare}:#{port}/"}
    else
      {origin <> "/", origin <> "/"}
    end
  end

  defp scan(where, pipeline, opts, before, found, scanned) do
    limit = Keyword.fetch!(opts, :limit)

    with {:ok, page} <- page(where, before, opts) do
      only = Keyword.get(opts, :only, fn _exchange -> true end)

      matching =
        for exchange <- page, only.(exchange), matches?(exchange, pipeline), do: exchange.id

      found = found ++ matching
      scanned = scanned + length(page)

      cond do
        length(found) >= limit ->
          {:ok, %{ids: Enum.take(found, limit), scanned: scanned, more?: false}}

        length(page) < @page ->
          {:ok, %{ids: found, scanned: scanned, more?: false}}

        scanned >= @scan_max ->
          {:ok, %{ids: found, scanned: scanned, more?: true}}

        true ->
          scan(where, pipeline, opts, List.last(page).id, found, scanned)
      end
    end
  end

  defp matches?(exchange, pipeline),
    do: match?({[_], []}, FlowRun.split_matching(exchange, [pipeline]))

  defp at_origin(origin) do
    {bare, with_port} = spellings(origin)

    Ash.Expr.expr(
      fragment(
        "(starts_with(lower(?), ?) OR starts_with(lower(?), ?))",
        url,
        ^bare,
        url,
        ^with_port
      )
    )
  end

  # What a pipeline's own step sent to a reverse site is not a request of a
  # client's.
  defp page({tenant_id, which, from}, before, opts) do
    query =
      HttpExchange
      |> Ash.Query.filter(
        tenant_id == ^tenant_id and id >= ^from and id < ^before and direction == :reverse and
          is_nil(parent_exchange_id)
      )
      |> Ash.Query.filter(^which)
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.limit(@page)

    case Ash.read(query, actor: Keyword.fetch!(opts, :actor), tenant: tenant_id) do
      {:ok, exchanges} ->
        {:ok, exchanges}

      {:error, error} ->
        Logger.error("Could not read the requests to compare in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Runs the exchanges `ids` through `pipeline` (stored form; `pipelines` are the
  tenant's), in the order given. Options:

    * `:actor` (required) and `:tenant` (its id, required): who reads;
    * `:describe` (required): what is kept of an exchange, as `request`;
    * `:summarise` (required): the findings of a `t:FlowRun.t/0`;
    * `:progress`: called with how many are done, after each;
    * `:run`: `FlowRun.run/4`'s options.
  """
  @spec run([String.t()], map(), [map()], keyword()) :: [result()]
  def run(ids, pipeline, pipelines, opts) do
    progress = Keyword.get(opts, :progress, fn _done -> :ok end)

    ids
    |> Task.async_stream(&one(&1, pipeline, pipelines, opts),
      max_concurrency: @concurrency,
      # A run has its own time limit (`Pipelines.TestRun`).
      timeout: :infinity
    )
    |> Enum.with_index(1)
    |> Enum.map(fn {{:ok, result}, done} ->
      progress.(done)
      result
    end)
  end

  defp one(id, pipeline, pipelines, opts) do
    tenant_id = Keyword.fetch!(opts, :tenant)

    case Ash.get(HttpExchange, id, actor: Keyword.fetch!(opts, :actor), tenant: tenant_id) do
      {:ok, exchange} ->
        request = Keyword.fetch!(opts, :describe).(exchange)
        Map.merge(%{id: id, request: request}, compared(exchange, pipeline, pipelines, opts))

      {:error, error} ->
        # Retention may have removed it since it was picked.
        Logger.warning("Exchange #{id} could not be read to compare it: #{inspect(error)}")
        %{id: id, request: nil, outcome: :not_compared, reason: :not_read, findings: []}
    end
  end

  # One request that cannot be compared does not end the rest.
  defp compared(exchange, pipeline, pipelines, opts) do
    case FlowRun.run(exchange, pipeline, pipelines, Keyword.get(opts, :run, [])) do
      {:ok, run} ->
        %{
          outcome: outcome(run),
          reason: nil,
          findings: run |> Keyword.fetch!(opts, :summarise).() |> Enum.uniq_by(&group/1)
        }

      {:error, reason} ->
        %{outcome: :not_compared, reason: reason, findings: []}
    end
  rescue
    error ->
      Logger.error(
        "Comparing exchange #{exchange.id} with pipeline #{pipeline.id} stopped: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      %{outcome: :not_compared, reason: :crashed, findings: []}
  end

  @doc """
  How a run counts. A step no recording can answer was not run, so nothing
  after it can be called the same.
  """
  @spec outcome(FlowRun.t() | map()) :: :same | :different | :not_compared
  def outcome(%{diff: %{result: :same}, not_replayable: [_ | _]}), do: :not_compared
  def outcome(%{diff: %{result: :not_comparable}}), do: :not_compared
  def outcome(%{diff: %{result: result}}), do: result

  @doc """
  Adds the results up. A finding is the first run's that had it, with `count`
  and `ids`, the requests that have it, the most frequent first. Ignored ones
  are counted, not listed. `requests` are the results with the `keys` of their
  findings in place of them.
  """
  @spec add_up([result()]) :: summary()
  def add_up(results) do
    {ignored, findings} =
      results
      |> Enum.flat_map(fn result -> Enum.map(result.findings, &{&1, result.id}) end)
      |> Enum.group_by(fn {finding, _id} -> group(finding) end)
      |> Enum.map(fn {_group, [{first, _id} | _] = found} ->
        Map.merge(first, %{count: length(found), ids: Enum.map(found, &elem(&1, 1))})
      end)
      |> Enum.split_with(&(&1.outcome == :ignored))

    %{
      total: length(results),
      counts: Enum.frequencies_by(results, & &1.outcome),
      findings: Enum.sort_by(findings, &{-&1.count, &1.key}),
      ignored: length(ignored),
      requests:
        Enum.map(results, fn result ->
          keys =
            for %{outcome: outcome, key: key} <- result.findings, outcome != :ignored, do: key

          result |> Map.delete(:findings) |> Map.put(:keys, keys)
        end)
    }
  end

  # The ignore rules look at values too (a body's size), so one difference may
  # be ignored in one request and count in the next.
  defp group(%{key: key, outcome: outcome}), do: {key, outcome == :ignored}
end
