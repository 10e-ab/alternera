defmodule Alternera.Integration.ReplayReverseSiteTest do
  @moduledoc """
  A replay of a reverse site's exchange goes back in by the door it came
  through. Through the forward door the site's pipelines ran as forward
  traffic, recorded as such, and a site's public name need not resolve from
  the proxy at all.
  """

  # async: false — starts both doors (their ports are global).
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.TestHelpers, only: [assert_eventually: 1]

  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.TrafficRepo
  alias AlterneraWeb.PipelinesLive.ReplayRequest

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  setup do
    %{port: _forward_port} = start_forward_proxy!()
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("replay")
    site = create_reverse_site!(tenant, hostname: host, answer_only: true)
    refresh_site_cache()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "replay: respond",
      host_pattern: host,
      enabled: true,
      priority: 10,
      on_receive: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
        }
      ]
    })

    %{tenant: tenant, site: site, host: host, http_port: listeners.http_port}
  end

  defp replay(ctx, overrides \\ %{}) do
    trace_id = Uniq.UUID.uuid7()

    result =
      ReplayExecutor.replay(
        Map.merge(
          %{
            method: "GET",
            url: "http://#{ctx.host}/parts/1",
            headers: [{"Host", ctx.host}],
            body: nil,
            client_protocol: "HTTP/1.1",
            tenant_id: ctx.tenant.id,
            direction: :reverse,
            trace_id: trace_id
          },
          overrides
        ),
        timeout: 10_000
      )

    {result, trace_id}
  end

  defp recorded(trace_id) do
    {:ok, trace} = Ecto.UUID.dump(trace_id)

    TrafficRepo.query!(
      "SELECT direction FROM http_exchanges WHERE trace_id = $1",
      [trace]
    ).rows
  end

  test "it is answered and recorded at the reverse door, in the sender's trace", ctx do
    {result, trace_id} = replay(ctx)

    assert {:ok, %{status: 200, body: "answered"}} = result
    assert_eventually(fn -> assert recorded(trace_id) == [["reverse"]] end)
  end

  test "a url that names the site's own port still goes to the door", ctx do
    {result, trace_id} = replay(ctx, %{url: "http://#{ctx.host}:#{ctx.http_port}/parts/1"})

    assert {:ok, %{status: 200}} = result
    assert_eventually(fn -> assert recorded(trace_id) == [["reverse"]] end)
  end

  test "a forward exchange to the same host stays at the forward door", ctx do
    {result, trace_id} = replay(ctx, %{direction: :forward})

    assert {:ok, %{status: 200}} = result
    assert_eventually(fn -> assert recorded(trace_id) == [["forward"]] end)
  end

  describe "a new request" do
    test "starts on http at a site with no certificate, which has no TLS", ctx do
      request = ReplayRequest.new(%{host_pattern: ctx.host, conditions: []}, ctx.tenant.id)

      assert request.url == "http://#{ctx.host}/"
      assert request.direction == :reverse
    end

    test "starts on https at a site with one", ctx do
      host = unique_hostname("replay-tls")
      {certificate, _material} = create_server_certificate!(ctx.tenant, hostname: host)

      create_reverse_site!(ctx.tenant,
        hostname: host,
        answer_only: true,
        server_certificate_id: certificate.id
      )

      refresh_site_cache()

      request = ReplayRequest.new(%{host_pattern: host, conditions: []}, ctx.tenant.id)

      assert request.url == "https://#{host}/"
    end
  end

  # F53: the host picks the site, and with it the tenant the request runs
  # and is recorded in, from loopback; another tenant's site, or a name no
  # site of this tenant has, never reaches the reverse door.
  @tag capture_log: true
  test "a host that is another tenant's site is refused, not dialled", ctx do
    other_tenant = create_reverse_tenant!()
    other_host = unique_hostname("replay-other")
    create_reverse_site!(other_tenant, hostname: other_host, answer_only: true)
    refresh_site_cache()

    {result, trace_id} =
      replay(ctx, %{url: "http://#{other_host}/parts/1", headers: [{"Host", other_host}]})

    assert {:error, message} = result
    assert message =~ "not a reverse site of this tenant"

    {unknown, _} = replay(ctx, %{url: "http://nowhere.invalid/", headers: []})
    assert {:error, _} = unknown

    Process.sleep(200)
    assert recorded(trace_id) == []
  end

  # The plain listener routes by the `Host` row the user's headers keep, so
  # a URL of this tenant's site with another tenant's name in `Host` would
  # reach that site.
  @tag capture_log: true
  test "a Host row naming another tenant's site is refused, not dialled", ctx do
    other_tenant = create_reverse_tenant!()
    other_host = unique_hostname("replay-other")
    create_reverse_site!(other_tenant, hostname: other_host, answer_only: true)
    refresh_site_cache()

    {result, trace_id} = replay(ctx, %{headers: [{"host", "#{other_host}:80"}]})

    assert {:error, message} = result
    assert message =~ "#{other_host} is not a reverse site of this tenant"

    Process.sleep(200)
    assert recorded(trace_id) == []
  end

  # F91: a replay reaches the reverse door from 127.0.0.1, so its failed
  # sign-ins counted against the address every loopback flow of the proxy
  # (forward-door replays, token fetches, key-set fetches) comes from.
  test "failed sign-ins of replays block loopback at that site only", ctx do
    update_reverse_site!(ctx.site, %{sign_in: :required})

    for _ <- 1..10 do
      {result, _} =
        replay(ctx, %{headers: [{"Host", ctx.host}, {"Authorization", "Bearer alternera_ck_x"}]})

      assert {:ok, %{status: 401}} = result
    end

    assert AuthRateLimiter.blocked?(AuthRateLimiter.site_key(ctx.site.id, "127.0.0.1"))

    refute AuthRateLimiter.blocked?("127.0.0.1")
  end

  test "with the listener off it says so", ctx do
    put_reverse_proxy_config(enabled: false)

    {result, _trace_id} = replay(ctx)

    assert {:error, "Could not replay at the reverse site: its listener is off"} = result
  end
end
