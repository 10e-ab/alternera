defmodule Alternera.Proxy.Streaming.WebSocketUpgradeRedactionTest do
  @moduledoc """
  A handshake is stored twice, as the upgrade's `http_exchanges` row and as
  the `websocket_sessions` row. Neither may hold a value the tenant's
  redaction lists name, nor one a matched Configuration step's lists add,
  whichever door the handshake came through and however it ended.

  async: false — the upgrade and the recorder run in their own processes,
  which reach the test's sandbox only in shared mode.
  """
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]
  import Ecto.Query

  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.Streaming.WebSocketUpgrade
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.TrafficRepo

  @redacted Alternera.DataRedactor.redacted_value()

  # Made-up values: none may be found anywhere in a stored row.
  @secrets ~w(req-secret query-secret dropped-secret resp-secret body-secret)

  setup do
    {proxy_inbound, client} = socket_pair()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    on_exit(fn -> for sock <- [proxy_inbound, client, listener], do: :gen_tcp.close(sock) end)

    %{proxy_inbound: proxy_inbound, client: client, listener: listener, port: port}
  end

  for direction <- [:forward, :reverse] do
    test "#{direction}: an accepted handshake is stored redacted in both rows", ctx do
      tenant = redacting_tenant()
      upgrade(ctx, tenant, unquote(direction), %{}, accepted())

      exchange = await_exchange(tenant, 101)
      assert exchange.request_headers["authorization"] == @redacted
      assert exchange.request_headers["x-room"] == "1"
      assert exchange.query_params == %{"token" => @redacted, "room" => "1"}
      assert List.wrap(header(exchange.response_headers, "set-cookie")) == [@redacted]
      assert exchange.direction == Atom.to_string(unquote(direction))

      session = await_session(tenant)
      assert session.query_params == %{"token" => @redacted, "room" => "1"}
      assert List.wrap(header(session.headers, "set-cookie")) == [@redacted]

      refute_secrets([exchange, session])
    end

    test "#{direction}: a declined handshake is stored redacted, its body too", ctx do
      tenant = redacting_tenant()
      upgrade(ctx, tenant, unquote(direction), %{}, declined())

      exchange = await_exchange(tenant, 403)
      assert exchange.request_headers["authorization"] == @redacted
      assert exchange.query_params["token"] == @redacted
      assert List.wrap(header(exchange.response_headers, "set-cookie")) == [@redacted]
      assert exchange.response_text_body =~ @redacted
      refute_secrets([exchange])
    end
  end

  test "a Configuration step's lists apply while the tenant's redaction is off", ctx do
    tenant = create_tenant(%{redaction_enabled: false})

    directives = %{
      redact_headers: ["authorization", "x-api-key", "set-cookie"],
      redact_query_params: ["token"]
    }

    upgrade(ctx, tenant, :forward, directives, accepted())

    exchange = await_exchange(tenant, 101)
    assert exchange.request_headers["authorization"] == @redacted
    assert exchange.query_params["token"] == @redacted
    assert List.wrap(header(exchange.response_headers, "set-cookie")) == [@redacted]

    refute_secrets([exchange, await_session(tenant)])
  end

  test "a Configuration step's body patterns apply to the messages, by side", ctx do
    tenant = create_tenant(%{redaction_enabled: false})

    directives = %{redact_request_body: ["ask-[a-z]+"], redact_response_body: ["answer-[a-z]+"]}
    payload = "ask-secret answer-secret"

    # A masked frame from the client, an unmasked one from the upstream.
    messages = {
      <<0x81, 1::1, byte_size(payload)::7, 0::32>> <> payload,
      <<0x81, byte_size(payload)>> <> payload
    }

    upgrade(ctx, tenant, :forward, directives, accepted(), messages)

    query =
      from(m in "websocket_messages",
        where: m.tenant_id == type(^tenant.id, :binary_id),
        select: {m.direction, m.payload_text}
      )

    assert_eventually(fn -> assert [_, _] = TrafficRepo.all(query) end, timeout: 5_000)

    assert Map.new(TrafficRepo.all(query)) == %{
             "client_to_server" => "#{@redacted} answer-secret",
             "server_to_client" => "ask-secret #{@redacted}"
           }
  end

  test "the correlation id is left out when a Configuration step redacts its header", ctx do
    tenant = correlating_tenant("X-Room")
    upgrade(ctx, tenant, :forward, %{redact_headers: ["x-room"]}, accepted())

    exchange = await_exchange(tenant, 101)
    assert exchange.request_headers["x-room"] == @redacted
    assert exchange.correlation_id == nil
  end

  test "the correlation id is kept when nothing redacts its header", ctx do
    tenant = correlating_tenant("X-Room")
    upgrade(ctx, tenant, :forward, %{redact_headers: ["authorization"]}, accepted())

    assert await_exchange(tenant, 101).correlation_id == "1"
  end

  test "a tenant without redaction keeps the handshake as it was sent", ctx do
    tenant = create_tenant(%{redaction_enabled: false, redact_headers: ["authorization"]})
    upgrade(ctx, tenant, :forward, %{}, accepted())

    exchange = await_exchange(tenant, 101)
    assert exchange.request_headers["authorization"] == "Bearer req-secret"
    assert exchange.query_params["token"] == "query-secret"
  end

  defp redacting_tenant do
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_headers: ["Authorization", "x-api-key", "set-cookie"],
        redact_query_params: ["token"],
        redact_body_patterns: ["body-secret"]
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp correlating_tenant(header) do
    %{redaction_enabled: false}
    |> create_tenant()
    |> ReverseProxyTestHelpers.set_correlation_header!(header)
  end

  defp accepted do
    "HTTP/1.1 101 Switching Protocols\r\n" <>
      "Upgrade: websocket\r\n" <>
      "Connection: Upgrade\r\n" <>
      "Set-Cookie: session=resp-secret\r\n" <>
      "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
  end

  defp declined do
    "HTTP/1.1 403 Forbidden\r\n" <>
      "Set-Cookie: session=resp-secret\r\n" <>
      "Content-Type: text/plain\r\n" <>
      "Content-Length: 14\r\n\r\nno body-secret"
  end

  # Runs one handshake to its end: the upstream gets the credentials as the
  # client sent them, and answers with `answer`.
  defp upgrade(ctx, tenant, direction, directives, answer, messages \\ nil) do
    headers = [
      {"host", "127.0.0.1:#{ctx.port}"},
      {"upgrade", "websocket"},
      {"connection", "Upgrade"},
      {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
      {"sec-websocket-version", "13"},
      {"authorization", "Bearer req-secret"},
      {"x-room", "1"}
    ]

    block = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end) <> "\r\n"
    target = "/ws?token=query-secret&room=1"

    parsed = %{
      raw: "GET #{target} HTTP/1.1\r\n" <> block,
      method: "GET",
      target: target,
      version: "HTTP/1.1",
      headers_block: block,
      headers: headers,
      dropped_forwarding: [{"x-api-key", "dropped-secret"}],
      metadata: %ExchangeMetadata{directives: directives},
      host: "127.0.0.1",
      port: ctx.port
    }

    state =
      Map.merge(
        %{
          inbound_socket: ctx.proxy_inbound,
          inbound_transport: :tcp,
          tenant_id: tenant.id,
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          ws_drain_timeout_ms: 100
        },
        reverse(direction, ctx.port)
      )

    task = run_upgrade_in_owner_task(state, parsed)

    {:ok, upstream} = :gen_tcp.accept(ctx.listener, 5_000)
    sent = read_until_double_crlf(upstream, <<>>, 5_000)
    assert sent =~ "Bearer req-secret"
    assert sent =~ "token=query-secret"

    :ok = :gen_tcp.send(upstream, answer)
    assert read_until_double_crlf(ctx.client, <<>>, 5_000) =~ "session=resp-secret"
    exchange_messages(ctx.client, upstream, messages)
    :ok = :gen_tcp.close(ctx.client)
    :ok = :gen_tcp.close(upstream)
    await_owner_task(task, 5_000)
  end

  defp exchange_messages(_client, _upstream, nil), do: :ok

  defp exchange_messages(client, upstream, {from_client, from_upstream}) do
    :ok = :gen_tcp.send(client, from_client)
    assert {:ok, ^from_client} = :gen_tcp.recv(upstream, byte_size(from_client), 5_000)
    :ok = :gen_tcp.send(upstream, from_upstream)
    assert {:ok, ^from_upstream} = :gen_tcp.recv(client, byte_size(from_upstream), 5_000)
  end

  defp reverse(:forward, _port), do: %{}

  defp reverse(:reverse, port) do
    %{
      reverse: %{
        site_id: Uniq.UUID.uuid7(),
        fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: port},
        host_header_policy: :preserve,
        forward_headers: true,
        client_ip: "127.0.0.1"
      }
    }
  end

  defp await_exchange(tenant, status) do
    await(
      from(e in "http_exchanges",
        where: e.tenant_id == type(^tenant.id, :binary_id) and e.status_code == ^status,
        select:
          map(e, [
            :url,
            :request_headers,
            :query_params,
            :dropped_request_headers,
            :response_headers,
            :response_text_body,
            :direction,
            :correlation_id
          ])
      )
    )
  end

  # Connected: the row then holds what the 101 brought.
  defp await_session(tenant) do
    await(
      from(s in "websocket_sessions",
        where:
          s.tenant_id == type(^tenant.id, :binary_id) and s.status in ["connected", "closed"],
        select: map(s, [:upstream_url, :query_params, :headers, :metadata])
      )
    )
  end

  defp await(query) do
    assert_eventually(fn -> assert [_row] = TrafficRepo.all(query) end, timeout: 5_000)
    TrafficRepo.one!(query)
  end

  # The response headers keep the upstream's spelling.
  defp header(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  defp refute_secrets(rows) do
    stored = inspect(rows, limit: :infinity, printable_limit: :infinity)
    for secret <- @secrets, do: refute(stored =~ secret, "#{secret} is stored: #{stored}")
  end

  # A pair of loopback sockets: the proxy's inbound side and the client's.
  defp socket_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
      :gen_tcp.close(listener)
    end)

    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)

    server =
      receive do
        {^ref, s} -> s
      after
        5_000 -> raise "accept timeout"
      end

    {server, client}
  end

  defp read_until_double_crlf(sock, acc, timeout_ms) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        binary_part(acc, 0, pos + 4)

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, chunk} -> read_until_double_crlf(sock, acc <> chunk, timeout_ms)
          {:error, reason} -> raise "recv failed: #{inspect(reason)} acc=#{inspect(acc)}"
        end
    end
  end

  # The relay calls `controlling_process` on the inbound socket, so the
  # process running the upgrade must own it first (see `WebSocketUpgradeTest`).
  defp run_upgrade_in_owner_task(state, parsed) do
    parent = self()
    ref = make_ref()
    go_ref = make_ref()

    pid =
      spawn(fn ->
        receive do
          {^go_ref, :go} -> :ok
        after
          5_000 -> exit(:no_go_signal)
        end

        send(parent, {ref, WebSocketUpgrade.upgrade_and_relay(state, parsed)})
      end)

    :ok = :gen_tcp.controlling_process(state.inbound_socket, pid)
    send(pid, {go_ref, :go})
    {pid, ref}
  end

  defp await_owner_task({_pid, ref}, timeout_ms) do
    receive do
      {^ref, result} -> result
    after
      timeout_ms -> flunk("upgrade task did not complete within #{timeout_ms}ms")
    end
  end
end
