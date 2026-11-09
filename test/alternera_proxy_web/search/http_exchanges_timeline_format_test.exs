defmodule AlterneraProxyWeb.Search.HttpExchangesTimelineFormatTest do
  @moduledoc """
  The HTTP type's Response Time buckets reach the chart in microseconds, as
  `response_time_us` stores them; a bucket nothing was timed in stays nil, a
  gap in the chart. They were once multiplied by 1000 on a belief that the
  column held milliseconds, so a 1.5 ms exchange drew at 1.5 s.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Search.Targets.HttpExchanges

  test "response times pass through in microseconds, and an empty bucket stays nil" do
    at = ~U[2026-11-09 12:00:00Z]

    buckets = [
      %{
        bucket_start: at,
        count: 2,
        avg_response_time: 1_500.0,
        p95_response_time: 2_000.0,
        max_response_time: 2_100.0
      },
      %{
        bucket_start: DateTime.add(at, 60),
        count: 0,
        avg_response_time: nil,
        p95_response_time: nil,
        max_response_time: nil
      }
    ]

    assert [measured, empty] = HttpExchanges.format_timeline_buckets("response_time", buckets)
    assert %{avg: 1_500.0, p95: 2_000.0, max: 2_100.0} = measured
    assert %{avg: nil, p95: nil, max: nil} = empty
  end
end
