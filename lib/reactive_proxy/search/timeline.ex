defmodule ReactiveProxy.Search.Timeline do
  @moduledoc """
  Timeline data aggregation for search visualization.

  Queries one time bucket at a time. Each call to `load_timeline_batch/2` runs
  a single COUNT query scoped to one bucket window (e.g. one 4-hour slice),
  then returns the next bucket as the continuation.

  ### Performance trade-off

  The per-bucket approach keeps each query fast regardless of total date range
  size, but the total chart-fill time scales linearly: N buckets × per-query
  latency. For `:minutes` resolution on a 2-hour range this is 120 sequential
  queries (~2.4 s at 20 ms/query P99). The LiveView uses `@timeline_batch_size`
  to run several buckets per Task and amortise the `send → handle_info`
  round-trip overhead.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7

  @slow_query_threshold_ms 500

  @doc """
  Ecto query timeout shared by all timeline modules: `SearchRepo`'s
  `statement_timeout` plus headroom, so PostgreSQL cancels first.
  """
  def query_timeout, do: ReactiveProxy.SearchRepo.query_timeout_ms()

  @doc "Slow-query warning threshold (ms) shared by all timeline modules."
  def slow_query_threshold_ms, do: @slow_query_threshold_ms

  @doc """
  Returns the repo to use for timeline queries.

  Defaults to `SearchRepo` (separate pool with higher statement_timeout).

  Reads the same `:search_repo` application key as `SearchLive.search_repo/0`,
  so both halves of a search page agree on their repo. Application env reaches
  every process; the per-process override this used to use (`Process.put(
  :timeline_repo, repo)`) did not, because neither a spawned `Task` nor the
  LiveView process a `LiveViewTest` drives inherits the caller's process
  dictionary — so timeline queries went to the real `SearchRepo` while the rest
  of the test ran against the sandboxed `Repo`, and only stayed visible because
  `DataCase` checked `SearchRepo` into the sandbox too. Same escape hatch as
  `Pipelines.Engine.traffic_repo/0`.
  """
  def repo, do: Application.get_env(:reactive_proxy, :search_repo, ReactiveProxy.SearchRepo)

  @type resolution ::
          :one_second | :seconds | :minutes | :ten_minutes | :hours | :four_hours | :days

  @type timeline_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer()
        }

  @doc """
  Returns the bucket duration in seconds for a given resolution.
  """
  @spec bucket_duration_seconds(resolution()) :: pos_integer()
  def bucket_duration_seconds(:one_second), do: 1
  def bucket_duration_seconds(:seconds), do: 10
  def bucket_duration_seconds(:minutes), do: 60
  def bucket_duration_seconds(:ten_minutes), do: 600
  def bucket_duration_seconds(:hours), do: 3600
  def bucket_duration_seconds(:four_hours), do: 14_400
  def bucket_duration_seconds(:days), do: 86_400

  @doc """
  Calculates the appropriate resolution based on time range.
  """
  @spec calculate_resolution(DateTime.t(), DateTime.t()) :: resolution()
  def calculate_resolution(from, to) do
    range_seconds = DateTime.diff(to, from, :second)

    cond do
      range_seconds <= 60 -> :one_second
      range_seconds <= 600 -> :seconds
      range_seconds < 7200 -> :minutes
      range_seconds < 43_200 -> :ten_minutes
      range_seconds < 172_800 -> :hours
      range_seconds < 1_209_600 -> :four_hours
      true -> :days
    end
  end

  @doc """
  Loads one time bucket at a time.

  continuation is the bucket_start DateTime to query (nil = start from the most recent bucket).
  Returns {:ok, [bucket], next_continuation} where next_continuation is the previous bucket_start,
  or nil when all buckets have been queried.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [timeline_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    load_one_bucket(request, continuation, fn base_query, bucket_start, bucket_end ->
      count = query_bucket_count(base_query, bucket_start, bucket_end)
      %{bucket_start: bucket_start, count: count}
    end)
  end

  @doc """
  Shared bucket-iteration primitive used by satellite timeline modules.

  `TimelineBodySize`, `TimelineResponseTime`, and `TimelineStatusCodes` call this
  directly so they can supply their own `bucket_query_fn` while re-using the
  bucket-boundary calculation and continuation bookkeeping from this module.

  `bucket_query_fn` is called with `(base_query, bucket_start, bucket_end)` and must
  return a map — typically `%{bucket_start: DateTime.t(), count: non_neg_integer(), ...}`.
  """
  @spec load_one_bucket(map(), term() | nil, (Ecto.Query.t(), DateTime.t(), DateTime.t() -> map())) ::
          {:ok, [map()], term() | nil} | {:error, term()}
  def load_one_bucket(request, continuation, bucket_query_fn) do
    resolution = request.resolution || calculate_resolution(request.from, request.to)
    bucket_seconds = bucket_duration_seconds(resolution)

    bucket_start = bucket_start_for(continuation, request.to, bucket_seconds)
    bucket_end = DateTime.add(bucket_start, bucket_seconds, :second)

    if DateTime.compare(bucket_end, request.from) != :gt do
      {:ok, [], nil}
    else
      base_query = build_base_query(request)

      try do
        bucket = bucket_query_fn.(base_query, bucket_start, bucket_end)

        prev_start = DateTime.add(bucket_start, -bucket_seconds, :second)

        # != :gt means bucket_start <= request.from — we've reached (or passed) the
        # beginning of the requested range, so there are no older buckets to query.
        next_continuation =
          if DateTime.compare(bucket_start, request.from) != :gt, do: nil, else: prev_start

        {:ok, [bucket], next_continuation}
      rescue
        e ->
          Logger.error(
            "[Timeline] Failed to query bucket #{inspect(bucket_start)}: #{inspect(e)}"
          )

          {:error, "Query failed: #{Exception.message(e)}"}
      end
    end
  end

  defp bucket_start_for(nil, to, bucket_seconds) do
    to_unix = DateTime.to_unix(to)
    bucket_unix = div(to_unix, bucket_seconds) * bucket_seconds

    # When `to` falls exactly on a bucket boundary (e.g. "Last 1 hour" ending at
    # 10:00:00), bucket_unix == to_unix and the first bucket queried is [to, to+step).
    # The base query already constrains requested_at <= to, so only the single instant
    # `to` falls in this bucket — it's effectively empty but costs one extra DB round-trip.
    case DateTime.from_unix(bucket_unix) do
      {:ok, dt} -> dt
      {:error, _} -> to
    end
  end

  defp bucket_start_for(continuation, _to, _bucket_seconds), do: continuation

  defp query_bucket_count(base_query, bucket_start, bucket_end) do
    query =
      base_query
      |> exclude(:select)
      |> exclude(:order_by)
      |> exclude(:limit)
      |> exclude(:offset)
      |> where(
        [e],
        e.id >= type(^UUIDv7.from_datetime(bucket_start), :binary_id) and
          e.id < type(^UUIDv7.from_datetime(bucket_end), :binary_id)
      )
      |> select([e], count(e.id))

    {time_us, result} = :timer.tc(fn -> repo().one(query, timeout: query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > @slow_query_threshold_ms do
      Logger.warning("[Timeline] Slow bucket query: #{time_ms}ms for #{bucket_start}")
    end

    result || 0
  end

  defp build_base_query(request) do
    if request[:base_query] do
      request.base_query
    else
      if request[:filters] do
        Logger.warning(
          "[Timeline] build_base_query: filters present but no base_query — filters will be ignored. " <>
            "Callers must supply base_query for filtered timeline results."
        )
      end

      tenant_id_binary = ensure_uuid_binary(request.tenant_id)

      from_id = UUIDv7.from_datetime(request.from)
      to_id = UUIDv7.upper_bound(request.to)

      from(e in "http_exchanges",
        where: e.tenant_id == ^tenant_id_binary,
        where: e.id >= type(^from_id, :binary_id),
        where: e.id <= type(^to_id, :binary_id)
      )
    end
  end

  defp ensure_uuid_binary(uuid) when is_binary(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, binary} -> binary
      :error -> uuid
    end
  end

  defp ensure_uuid_binary(uuid), do: uuid
end
