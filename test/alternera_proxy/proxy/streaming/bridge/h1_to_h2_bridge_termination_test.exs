defmodule AlterneraProxy.Proxy.Streaming.Bridge.H1ToH2BridgeTerminationTest do
  @moduledoc """
  Feature 038 on the H1-in / H2-out bridge (`H1PoolForwarder` +
  `H1ToH2Translator`): the translator's summary reason becomes the recorded
  termination, and a client that leaves before any head existed records NO
  status — not the translator's old best-effort 502 default.

  Harness: `bridging_h1_to_h2_e2e_test.exs` (raw H1 client socket → forwarder
  → real Bandit HTTP/2 upstream whose plug reports back and waits).
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Proxy.Streaming.H2FrameRouter
  alias AlterneraProxy.Proxy.Streaming.H2HolderRegistry
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.TrafficRepo

  @gate :h1_to_h2_bridge_termination_gate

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

    Application.put_env(:alternera_proxy, :streaming_bridge_h1_to_h2, true)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :streaming_bridge_h1_to_h2) end)

    AlterneraProxy.TestHelpers.register_gate!(@gate)
    # H2-only outbound makes `h1_outbound_disallowed?/1` true, so the forwarder
    # auto-engages the H1→H2 translator instead of the H1 pool.
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{allowed_outbound_protocols: [:h2c, :h2]})
    %{tenant: tenant}
  end

  defmodule HeldPlug do
    @behaviour Plug
    @gate :h1_to_h2_bridge_termination_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      send(@gate, {:upstream_has_request, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "released")
    end
  end

  defmodule StreamingPlug do
    @behaviour Plug
    @gate :h1_to_h2_bridge_termination_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("application/octet-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, :binary.copy("a", 4_096))
      send(@gate, {:upstream_sent_head, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      case Plug.Conn.chunk(conn, "tail") do
        {:ok, conn} -> conn
        {:error, _} -> conn
      end
    end
  end

  defmodule OkPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "h2-ok")
    end
  end

  defp start_bandit(plug) do
    {:ok, sup} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    on_exit(fn ->
      if Process.alive?(sup) do
        try do
          Supervisor.stop(sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    listener =
      sup
      |> Supervisor.which_children()
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {_ip, port} = ThousandIsland.Listener.listener_info(listener)
    {sup, port}
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)
    {client_sock, task}
  end

  defp abort_client(sock) do
    :inet.setopts(sock, linger: {true, 0})
    :gen_tcp.close(sock)
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  defp get_request(port, path) do
    "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
  end

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_phase, termination_reason, upstream_protocol " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, disp, phase, reason, proto]]}} ->
        %{
          status_code: status,
          termination: disp,
          termination_phase: phase,
          termination_reason: reason,
          upstream_protocol: proto
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  test "a complete bridged exchange records NO termination", %{tenant: tenant} do
    {_sup, port} = start_bandit(OkPlug)
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/ok"))
    assert drain(client) =~ "h2-ok"
    Task.shutdown(task, :brutal_kill)

    row = fetch_row(tenant.id)
    # Pins the path: the request went out over HTTP/2.
    assert row.upstream_protocol == "HTTP/2"
    assert row.status_code == 200
    assert is_nil(row.termination)
    assert row.termination_phase == nil
  end

  # H2-only outbound leaves no H1 pool to fall back to, so the bridge's own
  # 502 answers. Its holder wraps the dial failure, which the row and the
  # body used to lose (`unclassified`, "upstream unreachable").
  test "an address the SSRF guard refuses ⇒ 502, proxy_refused, refused_address", %{
    tenant: tenant
  } do
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    AlterneraProxy.SecureIngressTestHelpers.without_ssrf_allowlist(fn ->
      :ok = :gen_tcp.send(client, get_request(9, "/refused"))
      response = drain(client)
      assert response =~ "HTTP/1.1 502"
      assert response =~ "request blocked by SSRF protection"
    end)

    Task.shutdown(task, :brutal_kill)

    row = fetch_row(tenant.id)
    assert row.status_code == 502
    assert row.termination == "proxy_refused"
    assert row.termination_reason == "refused_address"
  end

  test "client gone mid-body ⇒ real status, client_aborted, response_body", %{tenant: tenant} do
    {_sup, port} = start_bandit(StreamingPlug)
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/stream"))

    assert_receive {:upstream_sent_head, plug}, 5_000
    assert {:ok, first} = :gen_tcp.recv(client, 0, 3_000)
    assert first =~ "HTTP/1.1 200"
    abort_client(client)
    # Release the upstream so the translator's next inbound write fails.
    send(plug, :respond)

    row = fetch_row(tenant.id)
    Task.shutdown(task, :brutal_kill)

    assert row.upstream_protocol == "HTTP/2"
    assert row.status_code == 200
    assert row.termination == "client_aborted"
    assert row.termination_phase == "response_body"
  end

  test "client gone before any head ⇒ NO status (not the translator's 502 default)", %{
    tenant: tenant
  } do
    {_sup, port} = start_bandit(HeldPlug)
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/held"))

    assert_receive {:upstream_has_request, plug}, 5_000
    abort_client(client)
    send(plug, :respond)

    row = fetch_row(tenant.id)
    Task.shutdown(task, :brutal_kill)

    assert row.upstream_protocol == "HTTP/2"
    assert row.status_code == nil
    assert row.termination == "client_aborted"
    assert row.termination_phase == "awaiting_response_head"
  end

  test "upstream dies mid-stream ⇒ real status, upstream_aborted, response_body", %{
    tenant: tenant
  } do
    {sup, port} = start_bandit(StreamingPlug)
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/dies"))

    assert_receive {:upstream_sent_head, _plug}, 5_000
    assert {:ok, first} = :gen_tcp.recv(client, 0, 3_000)
    assert first =~ "HTTP/1.1 200"
    # A graceful stop waits for the held plug; kill the upstream outright.
    Process.unlink(sup)
    Process.exit(sup, :kill)

    row = fetch_row(tenant.id)
    Task.shutdown(task, :brutal_kill)

    assert row.upstream_protocol == "HTTP/2"
    assert row.status_code == 200
    assert row.termination == "upstream_aborted"
    assert row.termination_phase == "response_body"
  end

  test "upstream RST_STREAM ⇒ upstream_aborted, NOT client_aborted", %{tenant: tenant} do
    # The inbound client here speaks HTTP/1.1 and has no way to reset a
    # stream, so a `{:rst_stream, _}` finalize reason on this path is ALWAYS
    # the upstream's. Routing it through `Termination`'s client-side RST
    # clause blamed the wrong side and stamped an `rst_stream_*` CLIENT
    # reason on an upstream abort.
    #
    # Bandit will not reliably emit RST_STREAM on demand, so the upstream is
    # scripted at the frame level: HEADERS + DATA (no END_STREAM), then
    # RST_STREAM(CANCEL).
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, upstream_port} = :inet.port(listener)
    parent = self()
    upstream = spawn_link(fn -> scripted_resetting_upstream(listener, parent) end)
    on_exit(fn -> Process.exit(upstream, :kill) end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(upstream_port, "/upstream-rst"))

    assert_receive :upstream_sent_head, 5_000
    assert {:ok, first} = :gen_tcp.recv(client, 0, 3_000)
    assert first =~ "HTTP/1.1 200"
    send(upstream, :reset_now)

    row = fetch_row(tenant.id)
    Task.shutdown(task, :brutal_kill)

    assert row.status_code == 200
    assert row.termination == "upstream_aborted"
    assert row.termination_reason == "upstream_reset"
  end

  # An H2 upstream whose DATA total disagrees with its own content-length has
  # framed its response wrongly (RFC 9113 §8.1.1). Both directions used to
  # fall through `Termination.classify/1` to `proxy_error / unclassified`.
  for {name, content_length, body} <- [
        {"short of", 10, "abcdef"},
        {"past", 4, "abcdefgh"}
      ] do
    test "DATA #{name} the upstream's content-length ⇒ upstream_aborted, upstream_protocol_error",
         %{tenant: tenant} do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)
      parent = self()

      upstream =
        spawn_link(fn ->
          scripted_misframing_upstream(listener, parent, unquote(content_length), unquote(body))
        end)

      on_exit(fn -> Process.exit(upstream, :kill) end)

      {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
      :ok = :gen_tcp.send(client, get_request(upstream_port, "/misframed"))

      assert_receive :upstream_sent_response, 5_000
      # The client gets the head, then a closed connection: its framing
      # cannot be completed honestly either way.
      received = drain(client)
      assert received =~ "HTTP/1.1 200"
      assert received =~ "content-length: #{unquote(content_length)}"

      row = fetch_row(tenant.id)
      Task.shutdown(task, :brutal_kill)

      assert row.upstream_protocol == "HTTP/2"
      assert row.status_code == 200
      assert row.termination == "upstream_aborted"
      assert row.termination_reason == "upstream_protocol_error"
      assert row.termination_phase == "response_body"
    end
  end

  # Serves a head declaring `content_length`, then one DATA frame carrying
  # `body` WITH END_STREAM.
  defp scripted_misframing_upstream(listener, parent, content_length, body) do
    {:ok, sock} = :gen_tcp.accept(listener, 5_000)
    ps = h2_server_handshake(sock)
    {{:headers, sid, _es?, _eh?, _block}, _ps} = server_recv_frame_of_type(sock, ps, :headers)

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":status", "200"},
        {"content-type", "text/plain"},
        {"content-length", Integer.to_string(content_length)}
      ])

    # HEADERS (END_HEADERS), then DATA (END_STREAM).
    :ok = :gen_tcp.send(sock, encode_frame(0x1, 0x4, sid, header_block))
    :ok = :gen_tcp.send(sock, encode_frame(0x0, 0x1, sid, body))
    send(parent, :upstream_sent_response)

    # Hold the socket open so a holder `{:closed, _}` cannot stand in for the
    # framing error.
    receive do
      :never -> :ok
    end
  end

  # ── scripted resetting upstream (fake h2c server) ────────────────────────
  #
  # Serves a chunked-shaped response head plus one DATA frame WITHOUT
  # END_STREAM, then RST_STREAMs on cue.
  defp scripted_resetting_upstream(listener, parent) do
    {:ok, sock} = :gen_tcp.accept(listener, 5_000)
    ps = h2_server_handshake(sock)
    {{:headers, sid, _es?, _eh?, _block}, _ps} = server_recv_frame_of_type(sock, ps, :headers)

    hpack = H2HpackCodecPair.new(4096, 4096)

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(hpack, [
        {":status", "200"},
        {"content-type", "application/octet-stream"}
      ])

    # HEADERS (END_HEADERS) + DATA, neither carrying END_STREAM.
    :ok = :gen_tcp.send(sock, encode_frame(0x1, 0x4, sid, header_block))
    :ok = :gen_tcp.send(sock, encode_frame(0x0, 0x0, sid, :binary.copy("a", 256)))
    send(parent, :upstream_sent_head)

    receive do
      :reset_now -> :ok
    after
      5_000 -> :ok
    end

    # RST_STREAM(CANCEL = 0x8).
    :ok = :gen_tcp.send(sock, encode_frame(0x3, 0x0, sid, <<0x8::32>>))

    # Hold the socket open — closing would race a holder `{:closed, _}`
    # broadcast into the exchange and mask the reset.
    receive do
      :never -> :ok
    end
  end

  # Server side of the H2Connector handshake: consume the 24-byte client
  # preface, then advertise empty server SETTINGS and ACK the client's.
  defp h2_server_handshake(sock) do
    {:ok, _preface} = :gen_tcp.recv(sock, 24, 5_000)
    :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x0, 0, <<>>))
    :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
    %{router: H2FrameRouter.new(), pending: []}
  end

  defp server_recv_frame_of_type(sock, %{pending: [frame | rest]} = ps, type) do
    if elem(frame, 0) == type do
      {frame, %{ps | pending: rest}}
    else
      server_recv_frame_of_type(sock, %{ps | pending: rest}, type)
    end
  end

  defp server_recv_frame_of_type(sock, %{pending: []} = ps, type) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(ps.router, bytes)
        server_recv_frame_of_type(sock, %{ps | router: router, pending: frames}, type)

      other ->
        raise "scripted upstream recv failed: #{inspect(other)}"
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end
end
