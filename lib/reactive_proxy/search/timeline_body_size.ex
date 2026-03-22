defmodule ReactiveProxy.Search.TimelineBodySize do
  @moduledoc """
  Timeline data aggregation for body size metrics over time.

  Queries one time bucket at a time. Each call to load_timeline_batch/2 runs
  a single query scoped to one bucket window, returning average and max
  request/response body sizes plus the total exchange count.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.Timeline

  @type body_size_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          avg_request_size: float(),
          avg_response_size: float(),
          max_request_size: non_neg_integer(),
          max_response_size: non_neg_integer()
        }

  @doc """
  Loads one time bucket at a time.

  continuation is the bucket_start DateTime to query (nil = start from the most recent bucket).
  Returns {:ok, [bucket], next_continuation} where next_continuation is the previous bucket_start,
  or nil when all buckets have been queried.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [body_size_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    Timeline.load_one_bucket(request, continuation, &query_body_size_bucket/3)
  end

  defp query_body_size_bucket(base_query, bucket_start, bucket_end) do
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
      |> select([e], %{
        count: count(e.id),
        avg_request_size: avg(coalesce(e.request_body_size, 0)),
        avg_response_size: avg(coalesce(e.response_body_size, 0)),
        max_request_size: max(coalesce(e.request_body_size, 0)),
        max_response_size: max(coalesce(e.response_body_size, 0))
      })

    {time_us, result} =
      :timer.tc(fn -> Timeline.repo().one(query, timeout: Timeline.query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning("[TimelineBodySize] Slow bucket query: #{time_ms}ms for #{bucket_start}")
    end

    # An aggregate SELECT without GROUP BY always returns one row in PostgreSQL.
    # However, aggregate functions (MAX, AVG) return NULL when no rows match —
    # COALESCE only applies per-row, so it doesn't help when count = 0. The || 0
    # guards below handle those NULL aggregates on empty buckets. DB errors are
    # caught by the rescue in Timeline.load_one_bucket/3.
    %{
      bucket_start: bucket_start,
      count: result.count,
      avg_request_size: parse_decimal(result.avg_request_size) || 0.0,
      avg_response_size: parse_decimal(result.avg_response_size) || 0.0,
      max_request_size: result.max_request_size || 0,
      max_response_size: result.max_response_size || 0
    }
  end

  defp parse_decimal(%Decimal{} = d), do: Decimal.to_float(d)
  defp parse_decimal(nil), do: nil
  defp parse_decimal(val) when is_float(val), do: val
  defp parse_decimal(val) when is_integer(val), do: val / 1

  defp parse_decimal(val) do
    Logger.warning("[TimelineBodySize] Unexpected decimal type: #{inspect(val)}")
    0.0
  end
end
