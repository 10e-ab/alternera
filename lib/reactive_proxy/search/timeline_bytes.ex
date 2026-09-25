defmodule ReactiveProxy.Search.TimelineBytes do
  @moduledoc """
  Timeline data aggregation for WebSocket message payload bytes over time.

  Queries one time bucket at a time. Each call to `load_timeline_batch/2` runs
  a single query scoped to one bucket window, returning the average, max and
  total `payload_size` of the messages in that bucket plus the message count.

  The request must carry a `base_query` on the `websocket_messages` table
  (binding 0 is the messages table; a join on the session is fine). The
  default base query `Timeline.build_base_query/1` builds targets
  `http_exchanges`, so without `base_query` the aggregates would read the
  wrong table.

  ## Bucket map

  Each bucket is:

      %{
        bucket_start: DateTime.t(),
        count: non_neg_integer(),
        avg_payload_size: float(),
        max_payload_size: non_neg_integer(),
        total_payload_size: non_neg_integer()
      }

  `count` is the number of messages in the bucket and is what a caller sums to
  get the total across buckets. A bucket with no messages has `count: 0`,
  `avg_payload_size: 0.0`, `max_payload_size: 0` and `total_payload_size: 0`.
  A `nil` `payload_size` counts as 0 bytes.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.Timeline

  @type bytes_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          avg_payload_size: float(),
          max_payload_size: non_neg_integer(),
          total_payload_size: non_neg_integer()
        }

  @doc """
  Loads one time bucket at a time.

  continuation is the bucket_start DateTime to query (nil = start from the most recent bucket).
  Returns {:ok, [bucket], next_continuation} where next_continuation is the previous bucket_start,
  or nil when all buckets have been queried.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [bytes_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    Timeline.load_one_bucket(request, continuation, &query_bytes_bucket/3)
  end

  defp query_bytes_bucket(base_query, bucket_start, bucket_end) do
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
        avg_payload_size: avg(coalesce(e.payload_size, 0)),
        max_payload_size: max(coalesce(e.payload_size, 0)),
        total_payload_size: sum(coalesce(e.payload_size, 0))
      })

    {time_us, result} =
      :timer.tc(fn -> Timeline.repo().one(query, timeout: Timeline.query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning("[TimelineBytes] Slow bucket query: #{time_ms}ms for #{bucket_start}")
    end

    # An aggregate SELECT without GROUP BY always returns one row in PostgreSQL,
    # but AVG, MAX and SUM return NULL when no rows match — COALESCE only
    # applies per row, so it does not help when count = 0. The || 0 guards
    # handle those NULL aggregates on empty buckets. SUM over an integer
    # column comes back as a bigint (integer) from Postgres; a Decimal is
    # still accepted defensively. DB errors are caught by the rescue in
    # Timeline.load_one_bucket/3.
    %{
      bucket_start: bucket_start,
      count: result.count,
      avg_payload_size: parse_decimal(result.avg_payload_size) || 0.0,
      max_payload_size: result.max_payload_size || 0,
      total_payload_size: parse_integer(result.total_payload_size) || 0
    }
  end

  defp parse_decimal(%Decimal{} = d), do: Decimal.to_float(d)
  defp parse_decimal(nil), do: nil
  defp parse_decimal(val) when is_float(val), do: val
  defp parse_decimal(val) when is_integer(val), do: val / 1

  defp parse_decimal(val) do
    Logger.warning("[TimelineBytes] Unexpected decimal type: #{inspect(val)}")
    0.0
  end

  defp parse_integer(%Decimal{} = d), do: d |> Decimal.round(0) |> Decimal.to_integer()
  defp parse_integer(nil), do: nil
  defp parse_integer(val) when is_integer(val), do: val
  defp parse_integer(val) when is_float(val), do: round(val)

  defp parse_integer(val) do
    Logger.warning("[TimelineBytes] Unexpected integer type: #{inspect(val)}")
    0
  end
end
