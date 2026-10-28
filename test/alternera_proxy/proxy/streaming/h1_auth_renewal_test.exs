defmodule AlterneraProxy.Proxy.Streaming.H1AuthRenewalTest do
  @moduledoc """
  The HTTP/1.1 door renews an Authorize step's token when the upstream
  answers 401 (`Proxy.AuthRenewal`): the 401 is held, the token renewed,
  and the request sent once more; the client sees only the answer to the
  renewed request. A renewal that fails passes the upstream's 401 on, a
  second 401 is not renewed again, and a request whose body streamed is
  not sent twice: its 401 is passed on and recorded as `unrenewable`.

  Harness: the forwarder on a loopback socket pair, a raw HTTP/1.1
  upstream that answers 401 to every token but the one it is told to
  accept, and a stubbed token endpoint that hands out `tok-1`, `tok-2`, …

  async: false — the token endpoint is stubbed globally
  (`StubInternalHttpClient`) and the token cache is a named process.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.AuthRenewal
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.TelemetryHelpers
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache

  @renewal [:alternera_proxy, :auth, :renewal]

  setup do
    Stub.install()
    {:ok, tokens} = Agent.start_link(fn -> 0 end)
    tenant = create_tenant()
    {:ok, tenant: tenant, tokens: tokens}
  end

  # ── harness ─────────────────────────────────────────────────────────────

  # Hands out `tok-1`, `tok-2`, …; `fail_from` makes every fetch from that
  # one on fail.
  defp token_endpoint(tokens, fail_from \\ nil) do
    Stub.stub(fn _req ->
      n = Agent.get_and_update(tokens, &{&1 + 1, &1 + 1})

      if fail_from && n >= fail_from,
        do: {:ok, %{status: 500, headers: [], body: "down"}},
        else: Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})
    end)
  end

  defp profile!(tenant, port, token_url \\ "https://idp.example.test/token") do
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
          token_url: token_url,
          client_id: "demo",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    AuthHostMatcher.invalidate(tenant.id)

    on_exit(fn ->
      AuthTokenCache.invalidate_profile(profile.id)
      AuthHostMatcher.invalidate(tenant.id)
    end)

    profile
  end

  # Before: Authorize; Implementation: the upstream.
  defp authorize_pipeline!(tenant) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "backend · auth",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      before: [%{"id" => "auth", "plugin" => "authorize", "settings" => %{}}],
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
  end

  # Answers 200 with the request body to `accept`ed tokens and 401 to the
  # rest, on keep-alive connections, telling the test each Authorization
  # it got and the body that came with it.
  # `rejection` is the 401's body (`expired` unless a test needs a large one).
  defp start_upstream(accept, rejection \\ "expired") do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    pid = spawn_link_in_tree(fn -> accept_loop(listener, test, {accept, rejection}) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    port
  end

  defp accept_loop(listener, test, accept) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        spawn_link_in_tree(fn -> serve(sock, test, accept, <<>>) end)
        accept_loop(listener, test, accept)

      _ ->
        :ok
    end
  end

  defp serve(sock, test, {accept, rejection} = answers, buffer) do
    with {:ok, head, rest} <- read_head(sock, buffer),
         {:ok, body, rest} <- read_body(sock, head, rest) do
      authorization = header(head, "authorization")
      send(test, {:upstream_got, authorization, body})

      response =
        if authorization in accept,
          do: "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body) + 2}\r\n\r\nok" <> body,
          else:
            "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer\r\n" <>
              "Content-Length: #{byte_size(rejection)}\r\n\r\n" <> rejection

      :ok = :gen_tcp.send(sock, response)
      serve(sock, test, answers, rest)
    end
  end

  defp read_head(sock, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_partial] ->
        case :gen_tcp.recv(sock, 0, 10_000) do
          {:ok, bytes} -> read_head(sock, buffer <> bytes)
          error -> error
        end
    end
  end

  defp read_body(sock, head, rest) do
    case header(head, "content-length") do
      nil -> {:ok, <<>>, rest}
      length -> read_exactly(sock, String.to_integer(length), rest)
    end
  end

  defp read_exactly(_sock, n, buffer) when byte_size(buffer) >= n,
    do: {:ok, binary_part(buffer, 0, n), binary_part(buffer, n, byte_size(buffer) - n)}

  defp read_exactly(sock, n, buffer) do
    case :gen_tcp.recv(sock, 0, 10_000) do
      {:ok, bytes} -> read_exactly(sock, n, buffer <> bytes)
      error -> error
    end
  end

  defp header(head, name) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [key, value] -> if String.downcase(key) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end

  defp start_forwarder(tenant) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    pdict = AlterneraProxy.SettingsCache.instance_pdict_entries()

    task =
      Task.async(fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    {client, task}
  end

  defp exchange(tenant, request) do
    {client, task} = start_forwarder(tenant)
    :ok = :gen_tcp.send(client, request)
    response = read_response(client)
    :gen_tcp.close(client)
    Task.await(task, 5_000)
    response
  end

  defp read_response(sock) do
    {:ok, head, rest} = read_head(sock, <<>>)
    {:ok, body, _rest} = read_body(sock, head, rest)
    [status_line | _] = String.split(head, "\r\n")
    [_version, status | _] = String.split(status_line, " ")
    {String.to_integer(status), body}
  end

  defp get(port),
    do: "GET /parts HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"

  defp post(port, body) do
    "POST /parts HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Length: #{byte_size(body)}\r\n" <>
      "Connection: close\r\n\r\n" <> body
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

  # ── tests ───────────────────────────────────────────────────────────────

  test "a 401 renews the token and the request goes once more", %{
    tenant: tenant,
    tokens: tokens
  } do
    token_endpoint(tokens)
    port = start_upstream(["Bearer tok-2"])
    profile!(tenant, port)
    authorize_pipeline!(tenant)
    ref = TelemetryHelpers.attach(@renewal)

    assert exchange(tenant, get(port)) == {200, "ok"}

    assert_received {:upstream_got, "Bearer tok-1", ""}
    assert_received {:upstream_got, "Bearer tok-2", ""}
    refute_received {:upstream_got, _, _}

    TelemetryHelpers.assert_event(ref, @renewal,
      metadata: %{tenant_id: tenant.id, outcome: :renewed}
    )

    assert await_renewal_fact(tenant.id) == "renewed"
  end

  test "a renewal that fails passes the upstream's 401 on", %{tenant: tenant, tokens: tokens} do
    token_endpoint(tokens, 2)
    port = start_upstream(["Bearer tok-2"])
    profile!(tenant, port)
    authorize_pipeline!(tenant)
    ref = TelemetryHelpers.attach(@renewal)

    {response, _log} =
      ExUnit.CaptureLog.with_log(fn -> exchange(tenant, get(port)) end)

    assert response == {401, "expired"}
    assert_received {:upstream_got, "Bearer tok-1", ""}
    refute_received {:upstream_got, _, _}

    TelemetryHelpers.assert_event(ref, @renewal,
      metadata: %{tenant_id: tenant.id, outcome: :failed}
    )
  end

  test "a 401 to the renewed token goes to the client", %{tenant: tenant, tokens: tokens} do
    token_endpoint(tokens)
    port = start_upstream([])
    profile!(tenant, port)
    authorize_pipeline!(tenant)

    assert exchange(tenant, get(port)) == {401, "expired"}

    assert_received {:upstream_got, "Bearer tok-1", ""}
    assert_received {:upstream_got, "Bearer tok-2", ""}
    refute_received {:upstream_got, _, _}
  end

  test "a body that streamed to the upstream is not sent again", %{
    tenant: tenant,
    tokens: tokens
  } do
    token_endpoint(tokens)
    port = start_upstream(["Bearer tok-2"])
    profile!(tenant, port)
    authorize_pipeline!(tenant)
    ref = TelemetryHelpers.attach(@renewal)

    {response, _log} =
      ExUnit.CaptureLog.with_log(fn -> exchange(tenant, post(port, ~s({"part":"P1"}))) end)

    assert response == {401, "expired"}
    assert_received {:upstream_got, "Bearer tok-1", ~s({"part":"P1"})}
    refute_received {:upstream_got, _, _}

    TelemetryHelpers.assert_event(ref, @renewal,
      metadata: %{tenant_id: tenant.id, outcome: :unrenewable}
    )

    assert await_renewal_fact(tenant.id) == "unrenewable"
  end

  # The proxy's own token fetch goes out through the forward door, so a
  # token endpoint on the API's host meets the Authorize pipeline: it must
  # pass as it came, Basic credentials included, and fetch nothing.
  test "a request to the profile's token URL goes on untouched", %{tenant: tenant} do
    test = self()

    Stub.stub(fn _req ->
      send(test, :token_fetched)
      Stub.json(%{"access_token" => "tok-x", "expires_in" => 3600})
    end)

    basic = "Basic " <> Base.encode64("demo:s3cret")
    port = start_upstream([basic])
    profile!(tenant, port, "http://127.0.0.1:#{port}/token")
    authorize_pipeline!(tenant)

    form = "grant_type=client_credentials"

    request =
      "POST /token HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nAuthorization: #{basic}\r\n" <>
        "Content-Length: #{byte_size(form)}\r\nConnection: close\r\n\r\n" <> form

    assert exchange(tenant, request) == {200, "ok" <> form}

    assert_received {:upstream_got, ^basic, ^form}
    refute_received :token_fetched
  end

  describe "through the bridge to an HTTP/2 upstream" do
    # Answers 200 to an accepted token and 401 to the rest, telling the test
    # what it got. Bandit speaks h2c, which a tenant preferring HTTP/2 dials.
    defmodule AuthPlug do
      @behaviour Plug

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, %{test: test, accept: accept}) do
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        authorization = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
        send(test, {:upstream_got, Plug.Conn.get_http_protocol(conn), authorization, body})

        if authorization in accept,
          do: Plug.Conn.send_resp(conn, 200, "ok" <> body),
          else: Plug.Conn.send_resp(conn, 401, "expired")
      end
    end

    defp h2_tenant, do: create_tenant(%{outbound_protocol_preference: :http2})

    defp h2_upstream(accept),
      do: AlterneraProxy.H2TestClient.start_bandit({AuthPlug, %{test: self(), accept: accept}})

    test "a 401 renews the token and the request goes once more", %{tokens: tokens} do
      tenant = h2_tenant()
      token_endpoint(tokens)
      port = h2_upstream(["Bearer tok-2"])
      profile!(tenant, port)
      authorize_pipeline!(tenant)

      assert exchange(tenant, get(port)) == {200, "ok"}
      assert_received {:upstream_got, :"HTTP/2", "Bearer tok-1", ""}
      assert_received {:upstream_got, :"HTTP/2", "Bearer tok-2", ""}
      refute_received {:upstream_got, _, _, _}
    end

    test "a request body goes again with the renewed token", %{tokens: tokens} do
      tenant = h2_tenant()
      token_endpoint(tokens)
      port = h2_upstream(["Bearer tok-2"])
      profile!(tenant, port)
      authorize_pipeline!(tenant)
      body = ~s({"part":"P1"})

      assert exchange(tenant, post(port, body)) == {200, "ok" <> body}
      assert_received {:upstream_got, :"HTTP/2", "Bearer tok-1", ^body}
      assert_received {:upstream_got, :"HTTP/2", "Bearer tok-2", ^body}
    end

    test "a body over the kept size is not sent again", %{tokens: tokens} do
      tenant = h2_tenant()
      token_endpoint(tokens)
      port = h2_upstream(["Bearer tok-2"])
      profile!(tenant, port)
      authorize_pipeline!(tenant)
      ref = TelemetryHelpers.attach(@renewal)
      body = String.duplicate("x", AuthRenewal.body_bytes() + 1)

      {response, _log} =
        ExUnit.CaptureLog.with_log(fn -> exchange(tenant, post(port, body)) end)

      assert response == {401, "expired"}
      assert_received {:upstream_got, :"HTTP/2", "Bearer tok-1", ^body}
      refute_received {:upstream_got, _, _, _}

      TelemetryHelpers.assert_event(ref, @renewal,
        metadata: %{tenant_id: tenant.id, outcome: :unrenewable}
      )

      assert await_renewal_fact(tenant.id) == "unrenewable"
    end

    test "a renewal that fails passes the upstream's 401 on", %{tokens: tokens} do
      tenant = h2_tenant()
      token_endpoint(tokens, 2)
      port = h2_upstream(["Bearer tok-2"])
      profile!(tenant, port)
      authorize_pipeline!(tenant)

      {response, _log} = ExUnit.CaptureLog.with_log(fn -> exchange(tenant, get(port)) end)

      assert response == {401, "expired"}
      assert_received {:upstream_got, _, "Bearer tok-1", ""}
      refute_received {:upstream_got, _, _, _}
    end
  end

  test "a body the door held for a body condition goes again", %{
    tenant: tenant,
    tokens: tokens
  } do
    # A pipeline with a body condition makes the door read the body before
    # the steps run: the body is held whole, so the request can go again.
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: 1_024},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    token_endpoint(tokens)
    port = start_upstream(["Bearer tok-2"])
    profile!(tenant, port)

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "backend · auth on a body",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [%{"type" => "request_body", "operator" => "contains", "value" => "P1"}],
      before: [%{"id" => "auth", "plugin" => "authorize", "settings" => %{}}],
      implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    body = ~s({"part":"P1"})

    assert exchange(tenant, post(port, body)) == {200, "ok" <> body}
    assert_received {:upstream_got, "Bearer tok-1", ^body}
    assert_received {:upstream_got, "Bearer tok-2", ^body}
  end

  test "a 401 too large to hold is a 502", %{tenant: tenant, tokens: tokens} do
    token_endpoint(tokens)
    port = start_upstream(["Bearer tok-2"], String.duplicate("x", 70_000))
    profile!(tenant, port)
    authorize_pipeline!(tenant)
    ref = TelemetryHelpers.attach(@renewal)

    {response, _log} = ExUnit.CaptureLog.with_log(fn -> exchange(tenant, get(port)) end)

    assert {502, _body} = response
    assert_received {:upstream_got, "Bearer tok-1", ""}
    refute_received {:upstream_got, _, _}

    TelemetryHelpers.assert_event(ref, @renewal,
      metadata: %{tenant_id: tenant.id, outcome: :failed}
    )
  end

  describe "a WebSocket handshake" do
    # Answers the handshake 101 to `Bearer tok-2` and 401 to anything else,
    # telling the test the Authorization each handshake had.
    defp ws_upstream do
      test = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      pid = spawn_link_in_tree(fn -> ws_accept_loop(listener, test) end)
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      port
    end

    defp ws_accept_loop(listener, test) do
      case :gen_tcp.accept(listener, 30_000) do
        {:ok, sock} ->
          {:ok, head, _rest} = read_head(sock, <<>>)
          authorization = header(head, "authorization")
          send(test, {:handshake, authorization})

          if authorization == "Bearer tok-2" do
            accept =
              (header(head, "sec-websocket-key") <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
              |> then(&:crypto.hash(:sha, &1))
              |> Base.encode64()

            :gen_tcp.send(
              sock,
              "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
                "Connection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n"
            )

            # Hold the upgraded connection until the test ends.
            receive do
              :stop -> :ok
            end
          else
            :gen_tcp.send(sock, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 7\r\n\r\nexpired")
            :gen_tcp.close(sock)
            ws_accept_loop(listener, test)
          end

        _ ->
          :ok
      end
    end

    defp upgrade(port) do
      key = Base.encode64(:crypto.strong_rand_bytes(16))

      "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\n" <>
        "Connection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
    end

    test "a 401 to the handshake renews the token and the handshake goes again", %{
      tenant: tenant,
      tokens: tokens
    } do
      token_endpoint(tokens)
      port = ws_upstream()
      profile!(tenant, port)
      authorize_pipeline!(tenant)

      {client, task} = start_forwarder(tenant)
      :ok = :gen_tcp.send(client, upgrade(port))
      {:ok, head, _rest} = read_head(client, <<>>)

      assert head =~ "HTTP/1.1 101"
      assert_receive {:handshake, "Bearer tok-1"}, 2_000
      assert_receive {:handshake, "Bearer tok-2"}, 2_000

      :gen_tcp.close(client)
      Task.shutdown(task, :brutal_kill)
    end

    test "a renewal that fails passes the handshake's 401 on", %{tenant: tenant, tokens: tokens} do
      token_endpoint(tokens, 2)
      port = ws_upstream()
      profile!(tenant, port)
      authorize_pipeline!(tenant)

      {client, task} = start_forwarder(tenant)
      :ok = :gen_tcp.send(client, upgrade(port))

      {{:ok, head, _rest}, _log} =
        ExUnit.CaptureLog.with_log(fn -> read_head(client, <<>>) end)

      assert head =~ "HTTP/1.1 401"
      assert_receive {:handshake, "Bearer tok-1"}, 2_000
      refute_receive {:handshake, _}, 200

      :gen_tcp.close(client)
      Task.shutdown(task, :brutal_kill)
    end
  end

  test "without an Authorize step a 401 is the client's", %{tenant: tenant, tokens: tokens} do
    token_endpoint(tokens)
    port = start_upstream([])

    assert exchange(tenant, get(port)) == {401, "expired"}
    assert_received {:upstream_got, nil, ""}
    refute_received {:upstream_got, _, _}
  end
end
