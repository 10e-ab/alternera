defmodule Alternera.Proxy.PassthroughStatsHostCapTest do
  @moduledoc """
  A passthrough record's host is the one the client asked for, counted
  before any upstream answers. A tenant keeps at most
  `max_hosts_per_minute/0` hosts per type and minute; the rest count under
  `other_host/0`, so the minute's term (copied out of ETS and back on every
  record) and its flush (one row per host) stay bounded.
  """
  # Each test uses its own tenant id; the collector is shared.
  use ExUnit.Case, async: true

  alias Alternera.Proxy.PassthroughStatsCollector

  test "hosts past the cap are counted under one entry" do
    tenant_id = Ecto.UUID.generate()
    cap = PassthroughStatsCollector.max_hosts_per_minute()
    sent = cap + 500

    for n <- 1..sent do
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http_passthrough,
        host: "h#{n}.attacker.test",
        request_count: 1
      })
    end

    # A call is queued behind the casts.
    stats = PassthroughStatsCollector.get_current_stats(tenant_id)
    hosts = stats.http.hosts

    assert map_size(hosts) <= cap + 1
    # Every request is still counted, under a host or the overflow entry.
    assert hosts |> Map.values() |> Enum.map(& &1.count) |> Enum.sum() == stats.http.requests

    # Unless the minute turned during the loop, the overflow entry holds the rest.
    if stats.http.requests == sent do
      assert hosts[PassthroughStatsCollector.other_host()].count == sent - cap
    end
  end
end
