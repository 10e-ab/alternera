defmodule ReactiveProxy.Telemetry.PassthroughMetricsTest do
  @moduledoc """
  `PassthroughMetrics` turns the proxy's three passthrough telemetry events
  into `PassthroughStatsCollector` records. Each event lands in its own bucket
  (intentional HTTPS, fallback HTTPS, plain HTTP), and an event without a
  tenant is dropped rather than crashing the handler — a raising handler is
  detached by `:telemetry` for good.

  Calls `handle_event/4` directly — what is under test is the mapping, not
  `:telemetry`'s dispatch. Every test works on a tenant id of its own, and
  `get_current_stats/1` is a call queued behind the handler's cast, so the
  record is in by the time it answers.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.Telemetry.PassthroughMetrics

  defp emit(event, measurements, metadata) do
    PassthroughMetrics.handle_event(
      [:reactive_proxy, :passthrough, event],
      measurements,
      metadata,
      nil
    )
  end

  test "a connection event counts as intentional HTTPS passthrough" do
    tenant_id = Ecto.UUID.generate()

    emit(:connection, %{count: 1, bytes_sent: 100, bytes_received: 250}, %{
      tenant_id: tenant_id,
      host: "bank.example.com",
      port: 443
    })

    stats = PassthroughStatsCollector.get_current_stats(tenant_id)

    assert stats.intentional.connections == 1
    assert stats.intentional.bytes_sent == 100
    assert stats.intentional.bytes_received == 250
    assert %{count: 1} = stats.intentional.hosts["bank.example.com"]
    assert stats.fallback.count == 0
    assert stats.http.requests == 0
  end

  test "a fallback event counts under its reason" do
    tenant_id = Ecto.UUID.generate()

    emit(:fallback, %{count: 1}, %{
      tenant_id: tenant_id,
      host: "pinned.example.com",
      port: 443,
      reason: :certificate_pinning
    })

    stats = PassthroughStatsCollector.get_current_stats(tenant_id)

    assert stats.fallback.count == 1
    assert stats.fallback.reasons == %{certificate_pinning: 1}
    assert %{count: 1} = stats.fallback.hosts["pinned.example.com"]
    assert stats.intentional.connections == 0
  end

  test "an http event counts a request with its status and timing" do
    tenant_id = Ecto.UUID.generate()

    emit(:http, %{count: 1, response_time_us: 234, bytes_received: 2048}, %{
      tenant_id: tenant_id,
      host: "http.example.com",
      status_code: 200
    })

    stats = PassthroughStatsCollector.get_current_stats(tenant_id)

    assert stats.http.requests == 1
    assert stats.http.status_codes == %{200 => 1}
    assert stats.http.min_response_time == 234
    assert stats.http.bytes_received == 2048
    assert %{count: 1} = stats.http.hosts["http.example.com"]
  end

  test "an event without a tenant is dropped without raising" do
    assert :ok = emit(:connection, %{count: 1}, %{tenant_id: nil, host: "nobody.example.com"})
  end
end
