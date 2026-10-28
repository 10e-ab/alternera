defmodule AlterneraProxy.Proxy.Streaming.H2AuthRenewalTest do
  @moduledoc """
  The HTTP/2 door renews an Authorize step's token when the upstream
  answers 401 (`Proxy.AuthRenewal`), to an HTTP/2 upstream (the holder
  path) and through the bridge to an HTTP/1.1 one (`H2ToH1Translator`):
  the 401 is held, the token renewed, and the request sent once more. A
  renewal that fails passes the upstream's 401 on. Through the bridge only
  a request without a body is sent again; a 401 to a request that cannot
  go again is passed on and recorded as `unrenewable`.

  Harness: `H2TestClient` against a port-0 Bandit upstream that answers
  401 to every token but the ones it accepts, and a stubbed token endpoint
  that hands out `tok-1`, `tok-2`, …

  async: false — the token endpoint is stubbed globally
  (`StubInternalHttpClient`), the token cache is a named process, and the
  live H2 holders are stopped between tests.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.Streaming.H2HolderRegistry
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.TelemetryHelpers
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache

  @renewal [:alternera_proxy, :auth, :renewal]

  # Answers 200 with `ok` and the request body to an accepted token, 401
  # to the rest, telling the test what it got.
  defmodule AuthPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, %{test: test, accept: accept} = opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      authorization = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
      send(test, {:upstream_got, authorization, body})

      if authorization in accept,
        do: Plug.Conn.send_resp(conn, 200, "ok" <> body),
        else: Plug.Conn.send_resp(conn, 401, Map.get(opts, :rejection, "expired"))
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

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

    Stub.install()
    {:ok, tokens} = Agent.start_link(fn -> 0 end)
    {:ok, tokens: tokens}
  end

  defp token_endpoint(tokens, fail_from \\ nil) do
    Stub.stub(fn _req ->
      n = Agent.get_and_update(tokens, &{&1 + 1, &1 + 1})

      if fail_from && n >= fail_from,
        do: {:ok, %{status: 500, headers: [], body: "down"}},
        else: Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})
    end)
  end

  defp setup_tenant(port, attrs, conditions \\ []) do
    tenant = AlterneraProxy.TestHelpers.create_tenant(attrs)

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "backend",
          host_pattern: "127.0.0.1",
          port: port,
          allow_http: true,
          grant_type: :oauth2_client_credentials,
          token_url: "https://idp.example.test/token",
          client_id: "demo",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "backend · auth",
      host_pattern: "127.0.0.1",
      enabled: true,
      conditions: conditions,
      before: [%{"id" => "auth", "plugin" => "authorize", "settings" => %{}}],
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    Pipelines.Engine.clear_cache(tenant.id)
    AuthHostMatcher.invalidate(tenant.id)

    on_exit(fn ->
      AuthTokenCache.invalidate_profile(profile.id)
      AuthHostMatcher.invalidate(tenant.id)
    end)

    tenant
  end

  # The recorded exchange's `auth_renewal` fact (`ExchangeMetadata`), as
  # the recorder wrote it; nil when it has none.
  defp await_renewal_fact(tenant_id, attempts \\ 150) do
    result =
      AlterneraProxy.TrafficRepo.query(
        "SELECT metadata->>'auth_renewal' FROM http_exchanges WHERE tenant_id = $1 " <>
          "ORDER BY requested_at DESC LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[fact]]}} ->
        fact

      _ when attempts > 0 ->
        Process.sleep(20)
        await_renewal_fact(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  # The response on `sid`: `{status, body}`.
  defp await_response(conn, sid) do
    case recv_content_frame(conn) do
      {{:headers, ^sid, end_stream?, true, block}, conn} ->
        {:ok, decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
        conn = %{conn | hpack: hpack}
        status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
        {body, _conn} = if end_stream?, do: {"", conn}, else: drain_body(conn, sid, "")
        {status, body}

      {{:rst_stream, ^sid, code}, _conn} ->
        {:rst, code}

      {_other, conn} ->
        await_response(conn, sid)
    end
  end

  defp upstream(accept, rejection \\ "expired"),
    do: start_bandit({AuthPlug, %{test: self(), accept: accept, rejection: rejection}})

  defp h2_upstream_tenant(port), do: setup_tenant(port, %{})

  defp bridged_tenant(port),
    do: setup_tenant(port, %{allowed_outbound_protocols: [:http1, :https1]})

  describe "to an HTTP/2 upstream" do
    test "a 401 renews the token and the request goes once more", %{tokens: tokens} do
      token_endpoint(tokens)
      port = upstream(["Bearer tok-2"])
      tenant = h2_upstream_tenant(port)
      ref = TelemetryHelpers.attach(@renewal)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/parts"))

      assert await_response(conn, 1) == {"200", "ok"}
      assert_received {:upstream_got, "Bearer tok-1", ""}
      assert_received {:upstream_got, "Bearer tok-2", ""}
      refute_received {:upstream_got, _, _}

      TelemetryHelpers.assert_event(ref, @renewal,
        metadata: %{tenant_id: tenant.id, outcome: :renewed}
      )
    end

    test "a request body goes again with the renewed token", %{tokens: tokens} do
      token_endpoint(tokens)
      port = upstream(["Bearer tok-2"])
      tenant = h2_upstream_tenant(port)
      body = ~s({"part":"P1"})

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, post_headers("127.0.0.1:#{port}", "/parts"), body)

      assert await_response(conn, 1) == {"200", "ok" <> body}
      assert_received {:upstream_got, "Bearer tok-1", ^body}
      assert_received {:upstream_got, "Bearer tok-2", ^body}
    end

    test "a renewal that fails passes the upstream's 401 on", %{tokens: tokens} do
      token_endpoint(tokens, 2)
      port = upstream(["Bearer tok-2"])
      tenant = h2_upstream_tenant(port)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/parts"))

      {response, _log} = ExUnit.CaptureLog.with_log(fn -> await_response(conn, 1) end)
      assert response == {"401", "expired"}
      assert_received {:upstream_got, "Bearer tok-1", ""}
      refute_received {:upstream_got, _, _}
    end

    test "a 401 to the renewed token goes to the client", %{tokens: tokens} do
      token_endpoint(tokens)
      port = upstream([])
      tenant = h2_upstream_tenant(port)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/parts"))

      assert await_response(conn, 1) == {"401", "expired"}
      assert_received {:upstream_got, "Bearer tok-1", ""}
      assert_received {:upstream_got, "Bearer tok-2", ""}
      refute_received {:upstream_got, _, _}
    end
  end

  describe "a request the door cannot send again" do
    # A body condition makes the door hold the body for the steps; the
    # stream opened from that hold does not keep it for a renewal.
    test "its 401 is passed on and recorded as unrenewable", %{tokens: tokens} do
      token_endpoint(tokens)
      port = upstream(["Bearer tok-2"])

      tenant =
        setup_tenant(
          port,
          %{body_matching_enabled: true, body_match_max_bytes: 1_024},
          [%{"type" => "request_body", "operator" => "contains", "value" => "P1"}]
        )

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      ref = TelemetryHelpers.attach(@renewal)
      body = ~s({"part":"P1"})

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, post_headers("127.0.0.1:#{port}", "/parts"), body)

      {response, _log} = ExUnit.CaptureLog.with_log(fn -> await_response(conn, 1) end)
      assert response == {"401", "expired"}
      assert_received {:upstream_got, "Bearer tok-1", ^body}
      refute_received {:upstream_got, _, _}

      TelemetryHelpers.assert_event(ref, @renewal,
        metadata: %{tenant_id: tenant.id, outcome: :unrenewable}
      )

      assert await_renewal_fact(tenant.id) == "unrenewable"
    end
  end

  describe "a 401 too large to hold" do
    test "to an HTTP/2 upstream goes to the client as it came", %{tokens: tokens} do
      token_endpoint(tokens)
      big = String.duplicate("x", 70_000)
      port = upstream(["Bearer tok-2"], big)
      tenant = h2_upstream_tenant(port)
      ref = TelemetryHelpers.attach(@renewal)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/parts"))
      # The body is larger than the default window.
      conn = open_receive_windows(conn, 1, 1_000_000)

      {response, _log} = ExUnit.CaptureLog.with_log(fn -> await_response(conn, 1) end)
      assert response == {"401", big}
      assert_received {:upstream_got, "Bearer tok-1", ""}
      refute_received {:upstream_got, _, _}

      TelemetryHelpers.assert_event(ref, @renewal,
        metadata: %{tenant_id: tenant.id, outcome: :failed}
      )
    end
  end

  describe "through the bridge to an HTTP/1.1 upstream" do
    test "a 401 renews the token and the request goes once more", %{tokens: tokens} do
      token_endpoint(tokens)
      port = upstream(["Bearer tok-2"])
      tenant = bridged_tenant(port)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/parts"))

      assert await_response(conn, 1) == {"200", "ok"}
      assert_received {:upstream_got, "Bearer tok-1", ""}
      assert_received {:upstream_got, "Bearer tok-2", ""}
    end

    test "a renewal that fails passes the upstream's 401 on", %{tokens: tokens} do
      token_endpoint(tokens, 2)
      port = upstream(["Bearer tok-2"])
      tenant = bridged_tenant(port)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/parts"))

      {response, _log} = ExUnit.CaptureLog.with_log(fn -> await_response(conn, 1) end)
      assert response == {"401", "expired"}
      refute_received {:upstream_got, "Bearer tok-2", _}
    end

    test "a request with a body is not sent again", %{tokens: tokens} do
      token_endpoint(tokens)
      port = upstream(["Bearer tok-2"])
      tenant = bridged_tenant(port)
      body = ~s({"part":"P1"})

      ref = TelemetryHelpers.attach(@renewal)

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, post_headers("127.0.0.1:#{port}", "/parts"), body)

      {response, _log} = ExUnit.CaptureLog.with_log(fn -> await_response(conn, 1) end)
      assert response == {"401", "expired"}
      assert_received {:upstream_got, "Bearer tok-1", ^body}
      refute_received {:upstream_got, _, _}

      TelemetryHelpers.assert_event(ref, @renewal,
        metadata: %{tenant_id: tenant.id, outcome: :unrenewable}
      )

      assert await_renewal_fact(tenant.id) == "unrenewable"
    end
  end
end
