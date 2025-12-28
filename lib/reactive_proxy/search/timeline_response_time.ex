defmodule ReactiveProxy.Search.TimelineResponseTime do
  @moduledoc """
  Timeline data aggregation for response time metrics over time.

  Aggregates HTTP exchanges with average, p95, and max response times in time buckets.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Search.Timeline

  @query_timeout 15_000
  @slow_query_threshold_ms 500
  @default_limit 50

  @type response_time_bucket :: %{
          bucket_start: DateTime.t(),
          avg_response_time: float(),
          p95_response_time: float(),
          max_response_time: float()
        }

  @doc """
  Loads a batch of response time timeline buckets for progressive loading.

  Returns buckets with average and p95 response times.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [response_time_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    resolution = request.resolution || Timeline.calculate_resolution(request.from, request.to)
    limit = request.limit || @default_limit
    offset = continuation || 0

    try do
      buckets = query_response_time_buckets(request, resolution, limit, offset)

      # Calculate next continuation
      next_offset = offset + length(buckets)
      all_bucket_count = count_total_buckets(request, resolution)

      next_continuation =
        if next_offset < all_bucket_count do
          next_offset
        else
          nil
        end

      {:ok, buckets, next_continuation}
    rescue
      e ->
        Logger.error("Failed to load response time timeline batch: #{inspect(e)}")
        {:error, "Query failed: #{Exception.message(e)}"}
    end
  end

  defp query_response_time_buckets(request, resolution, limit, offset) do
    base_query = build_base_query(request)

    # Select only needed columns (response_time_ms is already in the base query select)
    filtered_query =
      base_query
      |> exclude(:select)
      |> select([e], %{
        id: e.id,
        requested_at: e.requested_at,
        response_time_ms: e.response_time_ms
      })

    # Build aggregation query with response time stats
    query =
      case resolution do
        r when r in [:seconds, :quarter_hours, :four_hours] ->
          bucket_seconds = Timeline.bucket_duration_seconds(resolution)

          from(e in subquery(filtered_query),
            where: not is_nil(e.response_time_ms),
            select: %{
              bucket_start:
                fragment(
                  "to_timestamp(floor(extract(epoch from ?) / ?) * ?)",
                  e.requested_at,
                  ^bucket_seconds,
                  ^bucket_seconds
                ),
              avg_response_time: avg(e.response_time_ms),
              p95_response_time:
                fragment("PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY ?)", e.response_time_ms),
              max_response_time: max(e.response_time_ms)
            },
            group_by: 1,
            order_by: [desc: 1],
            limit: ^limit,
            offset: ^offset
          )

        _ ->
          interval = Timeline.resolution_to_trunc_interval(resolution)

          from(e in subquery(filtered_query),
            where: not is_nil(e.response_time_ms),
            select: %{
              bucket_start: fragment("date_trunc(?, ?)", ^interval, e.requested_at),
              avg_response_time: avg(e.response_time_ms),
              p95_response_time:
                fragment("PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY ?)", e.response_time_ms),
              max_response_time: max(e.response_time_ms)
            },
            group_by: 1,
            order_by: [desc: 1],
            limit: ^limit,
            offset: ^offset
          )
      end

    {time_us, query_result} =
      :timer.tc(fn ->
        Repo.all(query, timeout: @query_timeout)
      end)

    time_ms = div(time_us, 1000)

    if time_ms > @slow_query_threshold_ms do
      Logger.warning(
        "[TimelineResponseTime] Slow buckets query: #{time_ms}ms (limit=#{limit}, offset=#{offset})"
      )
    end

    case query_result do
      results when is_list(results) ->
        Enum.map(results, fn result ->
          %{
            bucket_start: normalize_timestamp(result.bucket_start),
            avg_response_time: parse_decimal(result.avg_response_time) || 0.0,
            p95_response_time: parse_decimal(result.p95_response_time) || 0.0,
            max_response_time: parse_decimal(result.max_response_time) || 0.0
          }
        end)

      {:error, error} ->
        Logger.error("[TimelineResponseTime] Query failed: #{inspect(error)}")
        []
    end
  end

  defp count_total_buckets(request, resolution) do
    base_query = build_base_query(request)
    base_query = exclude(base_query, :select)

    # Only count buckets that have response time data
    base_query = where(base_query, [e], not is_nil(e.response_time_ms))

    query =
      case resolution do
        r when r in [:seconds, :quarter_hours, :four_hours] ->
          bucket_seconds = Timeline.bucket_duration_seconds(resolution)

          base_query
          |> select(
            [e],
            count(
              fragment(
                "to_timestamp(floor(extract(epoch from ?) / ?) * ?)",
                e.requested_at,
                ^bucket_seconds,
                ^bucket_seconds
              ),
              :distinct
            )
          )

        _ ->
          interval = Timeline.resolution_to_trunc_interval(resolution)

          base_query
          |> select(
            [e],
            count(fragment("date_trunc(?, ?)", ^interval, e.requested_at), :distinct)
          )
      end

    Repo.one(query, timeout: @query_timeout) || 0
  end

  defp build_base_query(request) do
    if request[:base_query] do
      request.base_query
    else
      tenant_id_binary = ensure_uuid_binary(request.tenant_id)

      from(e in "http_exchanges",
        where: e.tenant_id == ^tenant_id_binary,
        where: e.requested_at >= ^request.from,
        where: e.requested_at <= ^request.to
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

  defp normalize_timestamp(%NaiveDateTime{} = ndt) do
    DateTime.from_naive!(ndt, "Etc/UTC")
  end

  defp normalize_timestamp(%DateTime{} = dt), do: dt
  defp normalize_timestamp(other), do: other

  # Parse Decimal to float for JSON serialization
  defp parse_decimal(%Decimal{} = d), do: Decimal.to_float(d)
  defp parse_decimal(nil), do: nil
  defp parse_decimal(val) when is_float(val), do: val
  defp parse_decimal(val) when is_integer(val), do: val / 1
end
