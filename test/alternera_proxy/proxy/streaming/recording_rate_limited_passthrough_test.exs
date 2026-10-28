defmodule AlterneraProxy.Proxy.Streaming.RecordingRateLimitedPassthroughTest do
  @moduledoc """
  A completed exchange the tenant's recording rate limit keeps out of the
  exchange table was still served, so the recorder reports it to the
  passthrough collector under reason `"rate_limited_http"` — the key the
  Passthrough tab's Rate Limited card and Reason filter read. A manual
  recording pause skips the row too but is not a rate limit and is not
  counted.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.PassthroughStatsCollector
  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.RateLimiting.{RateLimitChecker, RateLimitManager}

  @moduletag :use_traffic_repo

  # A ceiling of one per minute, not per second: the window resets on a
  # timer, and a per-second one let the second emit through whenever a
  # slow runner crossed a reset between the two.
  setup do
    tenant =
      create_tenant(%{
        rate_limit_enabled: true,
        rate_limit_http_per_minute: 1
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp acc_with_head(status) do
    [
      record_id: Uniq.UUID.uuid7(),
      request_headers: [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "upstream.test:8443"},
        {":path", "/limited"}
      ]
    ]
    |> Recording.start_stream()
    |> Recording.capture_response_headers([{":status", to_string(status)}])
  end

  defp ctx(tenant),
    do: %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"}

  # The collector is written with a cast; poll until it has the row.
  defp rate_limited_count(tenant_id, attempts \\ 50) do
    stats = PassthroughStatsCollector.get_current_stats(tenant_id)
    count = get_in(stats, [:http, :reasons, "rate_limited_http"]) || 0

    if count > 0 or attempts == 0 do
      {count, stats}
    else
      Process.sleep(20)
      rate_limited_count(tenant_id, attempts - 1)
    end
  end

  test "a completed exchange refused by the ceiling is counted as rate-limited passthrough",
       %{tenant: tenant} do
    # The first request fills the per-minute window.
    assert {:ok, _} = Recording.emit(acc_with_head(200), ctx(tenant))
    :sys.get_state(RateLimitManager.server_name())

    assert :noop = Recording.emit(acc_with_head(200), ctx(tenant))

    {count, stats} = rate_limited_count(tenant.id)
    assert count == 1
    assert stats.http.requests == 1
    assert stats.http.status_codes[200] == 1
    # Reported without the port, like the H1 forwarder's own passthrough rows.
    assert %{count: 1, reasons: %{"rate_limited_http" => 1}} = stats.http.hosts["upstream.test"]
  end

  test "a manual recording pause skips the row without counting it", %{tenant: tenant} do
    RateLimitChecker.manual_pause(tenant.id, :http)
    on_exit(fn -> RateLimitChecker.manual_resume(tenant.id, :http) end)

    assert :noop = Recording.emit(acc_with_head(200), ctx(tenant))

    {count, _stats} = rate_limited_count(tenant.id, 5)
    assert count == 0
  end
end
