defmodule ReactiveProxy.Search.TimelineStatusCodes do
  @moduledoc """
  Timeline data aggregation for status code distribution over time.

  Queries one time bucket at a time. Each call to load_timeline_batch/2 runs
  a single query scoped to one bucket window, returning counts per status code
  group (2xx, 3xx, 4xx, 5xx) plus the total exchange count.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.Timeline

  @type status_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          status_2xx: non_neg_integer(),
          status_3xx: non_neg_integer(),
          status_4xx: non_neg_integer(),
          status_5xx: non_neg_integer()
        }

  @doc """
  Loads one time bucket at a time.

  continuation is the bucket_start DateTime to query (nil = start from the most recent bucket).
  Returns {:ok, [bucket], next_continuation} where next_continuation is the previous bucket_start,
  or nil when all buckets have been queried.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [status_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    Timeline.load_one_bucket(request, continuation, &query_status_bucket/3)
  end

  defp query_status_bucket(base_query, bucket_start, bucket_end) do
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
        status_5xx:
          fragment(
            "COUNT(*) FILTER (WHERE ? >= 500)",
            e.status_code
          )
      })

    {time_us, result} =
      :timer.tc(fn -> Timeline.repo().one(query, timeout: Timeline.query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning("[TimelineStatusCodes] Slow bucket query: #{time_ms}ms for #{bucket_start}")
    end

    # An aggregate SELECT without GROUP BY always returns one row in PostgreSQL (never nil).
    # DB errors are caught by the rescue in Timeline.load_one_bucket/3.
    %{
      bucket_start: bucket_start,
      count: result.count,
      status_2xx: result.status_2xx || 0,
      status_3xx: result.status_3xx || 0,
      status_4xx: result.status_4xx || 0,
      status_5xx: result.status_5xx || 0
    }
  end
end
