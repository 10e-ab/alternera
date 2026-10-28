defmodule AlterneraProxy.Search.TimelineResponseTimeTerminationTest do
  @moduledoc """
  Feature 038 (FR-009): the response-time timeline counts every exchange but
  takes latency samples only from delivered ones. A client that gave up after
  40 s did not measure the upstream — its response time is time nobody waited
  for. A NULL termination is a pre-feature row and counts as completed.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Search.TimelineResponseTime

  setup do
    %{tenant: create_tenant()}
  end

  defp exchange(tenant, requested_at, attrs) do
    id = AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(requested_at)

    base = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/big",
      status_code: 200,
      requested_at: requested_at,
      responded_at: DateTime.add(requested_at, 100, :millisecond),
      response_time_us: 100_000,
      client_ip: "127.0.0.1"
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.Changeset.force_change_attribute(:id, id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp load_all(request, continuation, acc) do
    {:ok, buckets, next} = TimelineResponseTime.load_timeline_batch(request, continuation)
    if next, do: load_all(request, next, acc ++ buckets), else: acc ++ buckets
  end

  defp number(nil), do: nil
  defp number(%Decimal{} = d), do: Decimal.to_float(d)
  defp number(n) when is_number(n), do: n * 1.0

  test "aborted exchanges are counted but never sampled", %{tenant: tenant} do
    now = DateTime.utc_now()
    # All three rows inside ONE minute bucket, whatever second it is now.
    minute_start = %{now | second: 0, microsecond: {0, 0}}
    at = DateTime.add(minute_start, 5, :second)

    exchange(tenant, at, %{termination: nil, response_time_us: 100_000})
    # 40 s until a head nobody waited for.
    exchange(tenant, DateTime.add(at, 1, :second), %{
      termination: :client_aborted,
      termination_phase: :awaiting_response_head,
      termination_reason: :inbound_closed,
      response_time_us: 40_000_000
    })

    # Recorded before the feature: NULL termination, counts as completed.
    exchange(tenant, DateTime.add(at, 2, :second), %{response_time_us: 200_000})

    request = %{
      tenant_id: tenant.id,
      from: minute_start,
      to: DateTime.add(minute_start, 1, :minute),
      resolution: :minutes,
      filters: nil
    }

    buckets = load_all(request, nil, [])
    assert bucket = Enum.find(buckets, &(&1.count == 3)), "expected one bucket holding all rows"

    assert number(bucket.max_response_time) == 200_000.0
    assert number(bucket.avg_response_time) == 150_000.0
    assert number(bucket.p95_response_time) < 1_000_000.0
  end
end
