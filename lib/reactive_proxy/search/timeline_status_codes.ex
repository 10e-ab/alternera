defmodule ReactiveProxy.Search.TimelineStatusCodes do
  @moduledoc """
  Timeline data aggregation for status code distribution over time.

  Aggregates HTTP exchanges by status code groups (2xx, 3xx, 4xx, 5xx) in time buckets.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Search.Timeline

  @query_timeout 15_000
  @slow_query_threshold_ms 500
  @default_limit 50

  @type status_bucket :: %{
          bucket_start: DateTime.t(),
          status_2xx: non_neg_integer(),
          status_3xx: non_neg_integer(),
          status_4xx: non_neg_integer(),
          status_5xx: non_neg_integer()
        }

  @doc """
  Loads a batch of status code timeline buckets for progressive loading.

  Returns buckets with counts for each status code group (2xx, 3xx, 4xx, 5xx).
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [status_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    resolution = request.resolution || Timeline.calculate_resolution(request.from, request.to)
    limit = request.limit || @default_limit
    offset = continuation || 0

    try do
      buckets = query_status_buckets(request, resolution, limit, offset)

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
        Logger.error("Failed to load status code timeline batch: #{inspect(e)}")
        {:error, "Query failed: #{Exception.message(e)}"}
    end
  end

  defp query_status_buckets(request, resolution, limit, offset) do
    base_query = build_base_query(request)

    # Select only needed columns
    filtered_query =
      base_query
      |> exclude(:select)
      |> select([e], %{id: e.id, requested_at: e.requested_at, status_code: e.status_code})

    # Build aggregation query with status code grouping
    query =
      case resolution do
        r when r in [:seconds, :quarter_hours, :four_hours] ->
          bucket_seconds = Timeline.bucket_duration_seconds(resolution)

          from(e in subquery(filtered_query),
            select: %{
              bucket_start:
                fragment(
                  "to_timestamp(floor(extract(epoch from ?) / ?) * ?)",
                  e.requested_at,
                  ^bucket_seconds,
                  ^bucket_seconds
                ),
              status_2xx:
                fragment(
                  "COUNT(*) FILTER (WHERE ? >= 200 AND ? < 300)",
                  e.status_code,
                  e.status_code
                ),
              status_3xx:
                fragment(
                  "COUNT(*) FILTER (WHERE ? >= 300 AND ? < 400)",
                  e.status_code,
                  e.status_code
                ),
              status_4xx:
                fragment(
                  "COUNT(*) FILTER (WHERE ? >= 400 AND ? < 500)",
                  e.status_code,
                  e.status_code
                ),
              status_5xx: fragment("COUNT(*) FILTER (WHERE ? >= 500)", e.status_code)
            },
            group_by: 1,
            order_by: [desc: 1],
            limit: ^limit,
            offset: ^offset
          )

        _ ->
          interval = Timeline.resolution_to_trunc_interval(resolution)

          from(e in subquery(filtered_query),
            select: %{
              bucket_start: fragment("date_trunc(?, ?)", ^interval, e.requested_at),
              status_2xx:
                fragment(
                  "COUNT(*) FILTER (WHERE ? >= 200 AND ? < 300)",
                  e.status_code,
                  e.status_code
                ),
              status_3xx:
                fragment(
                  "COUNT(*) FILTER (WHERE ? >= 300 AND ? < 400)",
                  e.status_code,
                  e.status_code
                ),
              status_4xx:
                fragment(
                  "COUNT(*) FILTER (WHERE ? >= 400 AND ? < 500)",
                  e.status_code,
                  e.status_code
                ),
              status_5xx: fragment("COUNT(*) FILTER (WHERE ? >= 500)", e.status_code)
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
        "[TimelineStatusCodes] Slow buckets query: #{time_ms}ms (limit=#{limit}, offset=#{offset})"
      )
    end

    case query_result do
      results when is_list(results) ->
        Enum.map(results, fn result ->
          %{
            bucket_start: normalize_timestamp(result.bucket_start),
            status_2xx: result.status_2xx || 0,
            status_3xx: result.status_3xx || 0,
            status_4xx: result.status_4xx || 0,
            status_5xx: result.status_5xx || 0
          }
        end)

      {:error, error} ->
        Logger.error("[TimelineStatusCodes] Query failed: #{inspect(error)}")
        []
    end
  end

  defp count_total_buckets(request, resolution) do
    base_query = build_base_query(request)
    base_query = exclude(base_query, :select)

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
end
