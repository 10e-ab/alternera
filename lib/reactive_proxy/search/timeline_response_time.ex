defmodule ReactiveProxy.Search.TimelineResponseTime do
  @moduledoc """
  Timeline data aggregation for response time metrics over time.

  Queries one time bucket at a time. Each call to load_timeline_batch/2 runs
  a single query scoped to one bucket window, returning avg, p95, and max
  response times plus the total exchange count.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.Timeline

  @type response_time_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          avg_response_time: float(),
          p95_response_time: float(),
          max_response_time: float()
        }

  @doc """
  Loads one time bucket at a time.

  continuation is the bucket_start DateTime to query (nil = start from the most recent bucket).
  Returns {:ok, [bucket], next_continuation} where next_continuation is the previous bucket_start,
  or nil when all buckets have been queried.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [response_time_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    Timeline.load_one_bucket(request, continuation, &query_response_time_bucket/3)
  end

  defp query_response_time_bucket(base_query, bucket_start, bucket_end) do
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
      # `count` takes every exchange; the three latency aggregates take only
      # DELIVERED ones (feature 038, FR-009) — an aborted exchange's response
      # time is time nobody waited for. NULL disposition = pre-feature row.
      |> select([e], %{
        count: count(e.id),
        avg_response_time:
          fragment(
            "AVG(?) FILTER (WHERE ? IS NOT NULL AND (? IS NULL OR ? = 'delivered'))",
            e.response_time_us,
            e.response_time_us,
            e.disposition,
            e.disposition
          ),
        p95_response_time:
          fragment(
            "PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY ?) FILTER (WHERE ? IS NOT NULL AND (? IS NULL OR ? = 'delivered'))",
            e.response_time_us,
            e.response_time_us,
            e.disposition,
            e.disposition
          ),
        max_response_time:
          fragment(
            "MAX(?) FILTER (WHERE ? IS NOT NULL AND (? IS NULL OR ? = 'delivered'))",
            e.response_time_us,
            e.response_time_us,
            e.disposition,
            e.disposition
          )
      })

    {time_us, result} =
      :timer.tc(fn -> Timeline.repo().one(query, timeout: Timeline.query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning("[TimelineResponseTime] Slow bucket query: #{time_ms}ms for #{bucket_start}")
    end

    # An aggregate SELECT without GROUP BY always returns one row in PostgreSQL (never nil).
    # DB errors are caught by the rescue in Timeline.load_one_bucket/3.
    %{
      bucket_start: bucket_start,
      count: result.count,
      avg_response_time: parse_decimal(result.avg_response_time) || 0.0,
      p95_response_time: parse_decimal(result.p95_response_time) || 0.0,
      max_response_time: parse_decimal(result.max_response_time) || 0.0
    }
  end

  defp parse_decimal(%Decimal{} = d), do: Decimal.to_float(d)
  defp parse_decimal(nil), do: nil
  defp parse_decimal(val) when is_float(val), do: val
  defp parse_decimal(val) when is_integer(val), do: val / 1

  defp parse_decimal(val) do
    Logger.warning("[TimelineResponseTime] Unexpected decimal type: #{inspect(val)}")
    0.0
  end
end
