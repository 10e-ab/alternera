defmodule Alternera.Proxy.Streaming.H2HolderCodecReverseAdmissionTest do
  @moduledoc """
  A reverse HTTP/2 stream is admitted under the name it carries: its
  `:authority`, or its `host` field when it has none, which must resolve to
  the connection's pinned site. A stream with neither names no site and is
  refused 421, as the HTTP/1.1 door refuses a request without `Host`.

  A stream without `:authority` used to be admitted unseen: its `host`,
  whatever it named, reached an HTTP/2 upstream of a `:preserve` site, and
  its empty host matched no host-scoped pipeline of the tenant.

  async: false — the streams resolve their site through the named
  `:reverse_proxy_vhosts` table, which these tests seed, and a
  `SiteCache.refresh/0` run by another test would empty it. The codec reads
  the tenant's pipelines, so the tenant is a real one in a shared sandbox:
  a made-up id read no list and answered 503 `pipelines_unavailable`
  whenever another test had left the engine evaluating.
  """
  use ExUnit.Case, async: false

  import Alternera.TestHelpers, only: [create_tenant: 1, checkout_proxy_repos!: 0]

  alias Alternera.H2TestClient
  alias Alternera.Proxy.SiteCache

  @vhosts_table :reverse_proxy_vhosts

  defmodule ReportHostPlug do
    @behaviour Plug

    @impl Plug
    def init(test_pid), do: test_pid

    @impl Plug
    def call(conn, test_pid) do
      send(test_pid, {:upstream_host, Plug.Conn.get_req_header(conn, "host")})
      Plug.Conn.send_resp(conn, 200, "served")
    end
  end

  setup ctx do
    checkout_proxy_repos!()
    tenant = create_tenant(ctx[:tenant] || %{})
    SiteCache.init_tables()
    unique = System.unique_integer([:positive])
    site_id = Ecto.UUID.generate()
    site_host = "site-#{unique}.admission.test"
    other_host = "other-#{unique}.admission.test"

    :ets.insert(@vhosts_table, [
      {site_host, %{site_id: site_id, tenant_id: tenant.id}},
      {other_host, %{site_id: Ecto.UUID.generate(), tenant_id: tenant.id}}
    ])

    on_exit(fn ->
      :ets.delete(@vhosts_table, site_host)
      :ets.delete(@vhosts_table, other_host)
    end)

    {:ok, tenant: tenant, site_id: site_id, site_host: site_host, other_host: other_host}
  end

  defp connect(ctx, upstream_port) do
    H2TestClient.connect(ctx.tenant.id,
      auth_info: %{},
      reverse: %{
        site_id: ctx.site_id,
        fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: upstream_port},
        host_header_policy: :preserve,
        forward_headers: false,
        client_ip: "127.0.0.1"
      }
    )
  end

  defp head(extra), do: [{":method", "GET"}, {":scheme", "https"}, {":path", "/x"}] ++ extra

  defp request(ctx, upstream_port, headers) do
    conn = connect(ctx, upstream_port)
    conn = H2TestClient.send_request(conn, 1, headers)
    {_conn, status, body, _headers} = H2TestClient.read_response(conn, 1)
    {status, body}
  end

  @tag timeout: 15_000
  test "a stream without :authority is served by its host field, which the upstream is sent",
       ctx do
    port = H2TestClient.start_bandit({ReportHostPlug, self()})

    assert {"200", "served"} = request(ctx, port, head([{"host", ctx.site_host}]))
    assert_receive {:upstream_host, [host]}, 5_000
    assert host == ctx.site_host
  end

  @tag timeout: 15_000
  test "a stream without :authority whose host names another site is refused", ctx do
    port = H2TestClient.start_bandit({ReportHostPlug, self()})

    assert {"421", _body} = request(ctx, port, head([{"host", ctx.other_host}]))
    assert {"421", _body} = request(ctx, port, head([{"host", "unknown.admission.test"}]))
    refute_received {:upstream_host, _}
  end

  @tag timeout: 15_000
  test "a stream with neither :authority nor host is refused", ctx do
    port = H2TestClient.start_bandit({ReportHostPlug, self()})

    assert {"421", _body} = request(ctx, port, head([]))
    refute_received {:upstream_host, _}
  end

  # A disabled bridge answers what every policy refusal answers
  # (`BridgePolicy.refusal_status/0`): 502 naming it, as the H1 pool answers
  # the same setting, recorded as a policy refusal. A reverse site with a
  # plaintext upstream is a condition the bridge engages on, so `:disabled`
  # turns it into the refusal; nothing is dialled.
  @tag timeout: 15_000
  @tag tenant: %{streaming_bridge_h2_to_h1: :disabled}
  test "a disabled bridge refuses with 502 bridge_not_allowed", ctx do
    assert {"502", body} = request(ctx, 9, head([{":authority", ctx.site_host}]))
    assert body =~ "Protocol bridge not allowed for this tenant (bridge_not_allowed)"
  end
end
