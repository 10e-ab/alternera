defmodule ReactiveProxy.Search.TimelineBodySize do
  @moduledoc """
  Timeline data aggregation for body size metrics over time.

  Aggregates HTTP exchanges with average and max request/response body sizes in time buckets.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Search.Timeline

  @query_timeout 15_000
  @slow_query_threshold_ms 500
  @default_limit 50

  @type body_size_bucket :: %{
          bucket_start: DateTime.t(),
          avg_request_size: float(),
          avg_response_size: float(),
          max_request_size: non_neg_integer(),
          max_response_size: non_neg_integer()
        }

  @doc """
  Loads a batch of body size timeline buckets for progressive loading.

  Returns buckets with average request and response body sizes.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [body_size_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    resolution = request.resolution || Timeline.calculate_resolution(request.from, request.to)
    limit = request.limit || @default_limit
    offset = continuation || 0

    try do
      buckets = query_body_size_buckets(request, resolution, limit, offset)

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
        Logger.error("Failed to load body size timeline batch: #{inspect(e)}")
        {:error, "Query failed: #{Exception.message(e)}"}
    end
  end

  defp query_body_size_buckets(request, resolution, limit, offset) do
    base_query = build_base_query(request)

    # Select only needed columns
    filtered_query =
      base_query
      |> exclude(:select)
      |> select([e], %{
        id: e.id,
        requested_at: e.requested_at,
        request_body_size: e.request_body_size,
        response_body_size: e.response_body_size
      })

    # Build aggregation query with body size stats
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
              avg_request_size: avg(coalesce(e.request_body_size, 0)),
              avg_response_size: avg(coalesce(e.response_body_size, 0)),
              max_request_size: max(coalesce(e.request_body_size, 0)),
              max_response_size: max(coalesce(e.response_body_size, 0))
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
              avg_request_size: avg(coalesce(e.request_body_size, 0)),
              avg_response_size: avg(coalesce(e.response_body_size, 0)),
              max_request_size: max(coalesce(e.request_body_size, 0)),
              max_response_size: max(coalesce(e.response_body_size, 0))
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
        "[TimelineBodySize] Slow buckets query: #{time_ms}ms (limit=#{limit}, offset=#{offset})"
      )
    end

    case query_result do
      results when is_list(results) ->
        Enum.map(results, fn result ->
          %{
            bucket_start: normalize_timestamp(result.bucket_start),
            avg_request_size: parse_decimal(result.avg_request_size) || 0.0,
            avg_response_size: parse_decimal(result.avg_response_size) || 0.0,
            max_request_size: result.max_request_size || 0,
            max_response_size: result.max_response_size || 0
          }
        end)

      {:error, error} ->
        Logger.error("[TimelineBodySize] Query failed: #{inspect(error)}")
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

  # Parse Decimal to float for JSON serialization
  defp parse_decimal(%Decimal{} = d), do: Decimal.to_float(d)
  defp parse_decimal(nil), do: nil
  defp parse_decimal(val) when is_float(val), do: val
  defp parse_decimal(val) when is_integer(val), do: val / 1
end
