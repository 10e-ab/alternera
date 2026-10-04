defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodecEffectiveTargetTest do
  @moduledoc """
  One target per HTTP/2 stream on the forward door (finding H2-6 of
  `docs/PROXY_SECURITY_REVIEW.md`).

  A forward-proxy client can name its target somewhere other than
  `:authority`: as an absolute URI in `:path`, or, on a cleartext connection
  whose `:authority` is the address it dialed, in `host` (`Http2Handler` hands
  that to the codec as `:upstream_authority_override`). The codec resolves
  the target once, before the rules run, so the rules that apply, the test
  that matches and the recorded URL are those of the host that is dialed.

  A real Bandit HTTP/1.1 upstream, the codec on the server end of a loopback
  pair, `ReactiveProxy.H2TestClient` as the client.
  """

  # async: false — `setup` stops every holder in the global `H2HolderRegistry`
  # and sets the :streaming_bridge_h2_to_h1 app env.

  use ExUnit.Case, async: false

  import ReactiveProxy.H2TestClient
  import ReactiveProxy.RoutingRuleFactory, only: [insert_routing_rule: 1]

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.Streaming.H2HolderRegistry
  alias ReactiveProxy.TrafficRepo

  # The host the client names in `:authority` while asking for another one.
  @named "named.example"

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()

    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    Application.put_env(:reactive_proxy, :streaming_bridge_h2_to_h1, true)
    on_exit(fn -> Application.delete_env(:reactive_proxy, :streaming_bridge_h2_to_h1) end)

    tenant = ReactiveProxy.TestHelpers.create_tenant(%{})

    # One rule per host, each leaving its mark on the request it matched.
    for {host, mark} <- [{@named, "x-rule-for-named"}, {"127.0.0.1", "x-rule-for-target"}] do
      insert_routing_rule(%{
        tenant_id: tenant.id,
        name: "marks #{host}",
        host_pattern: host,
        enabled: true,
        priority: 10,
        request_transformations: [%{"type" => "headers", "add" => %{mark => "1"}}]
      })
    end

    RoutingRuleEngine.clear_cache(tenant.id)

    %{tenant: tenant, port: start_bandit(__MODULE__.MarksPlug)}
  end

  # Answers with the rule marks and the Host the request arrived with.
  defmodule MarksPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      mark = fn name -> conn |> Plug.Conn.get_req_header(name) |> List.first() || "-" end

      body =
        "named=#{mark.("x-rule-for-named")} target=#{mark.("x-rule-for-target")} " <>
          "host=#{conn.host}"

      Plug.Conn.send_resp(conn, 200, body)
    end
  end

  defp get(conn, headers) do
    conn = send_request(conn, 1, headers)
    {_conn, status, body, _headers} = read_response(conn, 1)
    {status, body}
  end

  defp recorded_url(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT url FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[url]]}} ->
        url

      _ when attempts > 0 ->
        Process.sleep(30)
        recorded_url(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  # H2-10 of the same review: any integer was taken for a port.
  test "an :authority whose port is not a port is refused, not dialed", %{tenant: tenant} do
    conn = connect(tenant.id, auth_info: %{})

    conn =
      Enum.reduce([{1, "0"}, {3, "70000"}, {5, "-1"}], conn, fn {sid, port}, conn ->
        conn = send_request(conn, sid, get_headers("127.0.0.1:#{port}", "/"))
        assert {{:rst_stream, ^sid, _code}, conn} = recv_content_frame(conn)
        conn
      end)

    # The connection is still there for a stream that names a real port.
    port = start_bandit(__MODULE__.MarksPlug)
    conn = send_request(conn, 7, get_headers("127.0.0.1:#{port}", "/after"))
    assert {_conn, "200", _body, _headers} = read_response(conn, 7)
  end

  test "a request that names its target in :authority is the baseline",
       %{tenant: tenant, port: port} do
    conn = connect(tenant.id, auth_info: %{})

    assert {"200", body} = get(conn, get_headers("127.0.0.1:#{port}", "/plain"))
    assert body == "named=- target=1 host=127.0.0.1"
    assert recorded_url(tenant.id) == "http://127.0.0.1:#{port}/plain"
  end

  test "an absolute URI in :path is the target the rules and the recording see",
       %{tenant: tenant, port: port} do
    conn = connect(tenant.id, auth_info: %{})

    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", @named},
      {":path", "http://127.0.0.1:#{port}/abs?q=1"}
    ]

    assert {"200", body} = get(conn, headers)
    assert body == "named=- target=1 host=127.0.0.1"
    assert recorded_url(tenant.id) == "http://127.0.0.1:#{port}/abs?q=1"
  end

  test "the connection's host override is the target the rules and the recording see",
       %{tenant: tenant, port: port} do
    conn =
      connect(tenant.id, auth_info: %{}, upstream_authority_override: "127.0.0.1:#{port}")

    headers = [
      {":method", "GET"},
      {":scheme", "http"},
      {":authority", @named <> ":9999"},
      {":path", "/pinned"},
      {"host", "127.0.0.1:#{port}"}
    ]

    assert {"200", body} = get(conn, headers)
    assert body == "named=- target=1 host=127.0.0.1"
    assert recorded_url(tenant.id) == "http://127.0.0.1:#{port}/pinned"
  end
end
