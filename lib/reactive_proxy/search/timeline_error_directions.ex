defmodule ReactiveProxy.Search.TimelineErrorDirections do
  @moduledoc """
  Timeline data for SSL errors split by direction: per bucket, how many
  failures were on the upstream leg (the proxy refusing a server's
  certificate) and how many on the client leg (a client refusing the
  proxy's, or the proxy refusing a client certificate).

  The request must carry a `base_query` on the `certificate_errors` table.
  The split is by `error_direction` rather than `error_type`: the type has
  fifteen values, too many series for a stacked bar to stay readable, and
  the tree groups by type when that detail is wanted.

  Each bucket is `%{bucket_start, count, upstream, client_handshake}`;
  `count` is the total, which is what the Search page sums for the sort
  threshold. The two directions add up to `count`, since the attribute is
  non-null and takes only those two values.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.Timeline

  @type direction_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          upstream: non_neg_integer(),
          client_handshake: non_neg_integer()
        }

  @doc """
  Loads one time bucket at a time; same contract as
  `ReactiveProxy.Search.Timeline.load_timeline_batch/2`.
  """
  @spec load_timeline_batch(map(), term() | nil) ::
          {:ok, [direction_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    Timeline.load_one_bucket(request, continuation, &query_direction_bucket/3)
  end

  defp query_direction_bucket(base_query, bucket_start, bucket_end) do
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
        upstream: fragment("COUNT(*) FILTER (WHERE ? = 'upstream')", e.error_direction),
        client_handshake:
          fragment("COUNT(*) FILTER (WHERE ? = 'client_handshake')", e.error_direction)
      })

    {time_us, result} =
      :timer.tc(fn -> Timeline.repo().one(query, timeout: Timeline.query_timeout()) end)

    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning(
        "[TimelineErrorDirections] Slow bucket query: #{time_ms}ms for #{bucket_start}"
      )
    end

    %{
      bucket_start: bucket_start,
      count: result.count,
      upstream: result.upstream || 0,
      client_handshake: result.client_handshake || 0
    }
  end
end
