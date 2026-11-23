defmodule AlterneraProxy.Search.TimelinePipelineExecutions do
  @moduledoc """
  Timeline data for the Pipeline Executions search type, one bucket per call
  (same contract as `AlterneraProxy.Search.Timeline.load_timeline_batch/2`).
  The request must carry a `base_query` on the `pipeline_executions` table.

  * `load_outcomes_batch/2`: per bucket, how many executions succeeded and
    how many failed. `count` is the total, what the Search page sums for the
    sort threshold; a row whose `success` is NULL counts in neither series.
  * `load_duration_batch/3`: avg, p95 and max of one microsecond column,
    `step_time_us` (the time in this pipeline's own steps) or
    `response_time_us` (the exchange's, copied onto the row), or of
    `reductions`, the BEAM reductions the pipeline's steps cost, with
    `outside`, how many of them ran work outside the BEAM that those
    reductions leave out. Rows
    without the value are left out of the aggregates, so a bucket with none
    is a gap rather than a 0.
  """

  import Ecto.Query
  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Search.Timeline

  @duration_columns [:step_time_us, :response_time_us, :reductions]

  @type outcome_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          succeeded: non_neg_integer(),
          failed: non_neg_integer()
        }

  @type duration_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer(),
          avg: float() | nil,
          p95: float() | nil,
          max: float() | nil
        }

  @doc "Succeeded and failed executions per bucket."
  @spec load_outcomes_batch(map(), term() | nil) ::
          {:ok, [outcome_bucket()], term() | nil} | {:error, term()}
  def load_outcomes_batch(request, continuation \\ nil) do
    Timeline.load_one_bucket(request, continuation, &query_outcomes/3)
  end

  @doc "Avg, p95 and max of `column` (`#{inspect(@duration_columns)}`) per bucket."
  @spec load_duration_batch(map(), term() | nil, atom()) ::
          {:ok, [duration_bucket()], term() | nil} | {:error, term()}
  def load_duration_batch(request, continuation, column) when column in @duration_columns do
    Timeline.load_one_bucket(request, continuation, &query_duration(&1, &2, &3, column))
  end

  defp query_outcomes(base_query, bucket_start, bucket_end) do
    query =
      base_query
      |> in_bucket(bucket_start, bucket_end)
      |> select([e], %{
        count: count(e.id),
        succeeded: fragment("COUNT(*) FILTER (WHERE ? IS TRUE)", e.success),
        failed: fragment("COUNT(*) FILTER (WHERE ? IS FALSE)", e.success)
      })

    result = timed(query, bucket_start)

    %{
      bucket_start: bucket_start,
      count: result.count,
      succeeded: result.succeeded || 0,
      failed: result.failed || 0
    }
  end

  defp query_duration(base_query, bucket_start, bucket_end, column) do
    query =
      base_query
      |> in_bucket(bucket_start, bucket_end)
      |> select([e], %{
        count: count(e.id),
        avg: fragment("AVG(?)", field(e, ^column)),
        p95:
          fragment(
            "PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY ?)",
            field(e, ^column)
          ),
        max: fragment("MAX(?)", field(e, ^column)),
        outside: fragment("COUNT(*) FILTER (WHERE ? IS NOT NULL)", e.outside_kinds)
      })

    result = timed(query, bucket_start)

    %{
      bucket_start: bucket_start,
      count: result.count,
      avg: to_float(result.avg),
      p95: to_float(result.p95),
      max: to_float(result.max)
    }
    |> with_outside(result.outside, column)
  end

  # On the reductions graph, how many of the bucket's executions ran work
  # outside the BEAM (`outside_kinds` set), which their reductions leave
  # out: the chart marks the count as incomplete.
  defp with_outside(bucket, outside, :reductions), do: Map.put(bucket, :outside, outside || 0)
  defp with_outside(bucket, _outside, _column), do: bucket

  defp in_bucket(base_query, bucket_start, bucket_end) do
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
  end

  # An aggregate SELECT without GROUP BY always returns one row; a database
  # error is caught and logged by `Timeline.load_one_bucket/3`.
  defp timed(query, bucket_start) do
    {time_us, result} = :timer.tc(fn -> Timeline.repo().one(query) end)
    time_ms = div(time_us, 1000)

    if time_ms > Timeline.slow_query_threshold_ms() do
      Logger.warning(
        "[TimelinePipelineExecutions] Slow bucket query: #{time_ms}ms for #{bucket_start}"
      )
    end

    result
  end

  defp to_float(nil), do: nil
  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(value) when is_float(value), do: value
  defp to_float(value) when is_integer(value), do: value / 1
end
