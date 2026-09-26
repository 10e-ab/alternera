defmodule ReactiveProxy.Search.TimelineTransferBytes do
  @moduledoc """
  Timeline data for the span-row traffic types: the bytes the rows opened in
  each bucket carried, `bytes_sent` and `bytes_received`. WebSocket
  sessions and inbound and outbound connections all keep those two
  counters under those names, so one module serves the three.

  A row's counters cover its whole life, so a bucket's total is what the
  rows that opened in it moved, however long they stayed open; that is the
  same "opened in the range" rule the Search page's span rows follow. The
  request must carry a `base_query` on the type's table.

  Each bucket is `%{bucket_start, count, bytes_sent, bytes_received}`;
  `count` is the number of rows, which the Search page sums for the sort
  threshold. A NULL counter counts as 0.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.Timeline

  @type bytes_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          bytes_sent: non_neg_integer(),
          bytes_received: non_neg_integer()
        }

  @doc """
  Loads one time bucket at a time; same contract as
  `ReactiveProxy.Search.Timeline.load_timeline_batch/2`.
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
        [s],
        s.id >= type(^UUIDv7.from_datetime(bucket_start), :binary_id) and
          s.id < type(^UUIDv7.from_datetime(bucket_end), :binary_id)
      )
      |> select([s], %{
        count: count(s.id),
        bytes_sent: sum(coalesce(s.bytes_sent, 0)),
        bytes_received: sum(coalesce(s.bytes_received, 0))
      })

    {time_us, result} =
      :timer.tc(fn -> Timeline.repo().one(query, timeout: Timeline.query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning(
        "[TimelineTransferBytes] Slow bucket query: #{time_ms}ms for #{bucket_start}"
      )
    end

    # SUM over no rows is NULL, not 0; an integer SUM comes back as a bigint,
    # and a Decimal is accepted defensively.
    %{
      bucket_start: bucket_start,
      count: result.count,
      bytes_sent: to_integer(result.bytes_sent),
      bytes_received: to_integer(result.bytes_received)
    }
  end

  defp to_integer(nil), do: 0
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(%Decimal{} = d), do: d |> Decimal.round(0) |> Decimal.to_integer()
end
