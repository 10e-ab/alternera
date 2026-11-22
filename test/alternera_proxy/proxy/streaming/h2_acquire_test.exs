defmodule AlterneraProxy.Proxy.Streaming.H2AcquireTest do
  # T045g: Registry+DynamicSupervisor wiring + acquire/5 connect dance.
  #
  # Spins up a minimal raw H2 server in-process (TCP loopback) that
  # speaks just enough of the protocol to complete preface + SETTINGS
  # exchange. Verifies that acquire/5 connects, registers the holder
  # under the upstream key, and that a second acquire returns the same
  # holder.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.{
    H2AcquireCoordinator,
    H2ConnectionHolder,
    H2Connector,
    H2FrameRouter,
    H2HolderRegistry
  }

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  setup do
    # Registry/Supervisor are part of the application supervision tree,
    # but in case a previous test left holders registered, drain them.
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

    :ok
  end

  defp start_minimal_h2_server(opts \\ []) do
    parent = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        packet: :raw,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)

    server_pid =
      spawn_link(fn ->
        case :gen_tcp.accept(listener, 2_000) do
          {:ok, sock} ->
            :gen_tcp.close(listener)
            handle_one_h2_connection(sock, parent, opts)

          err ->
            send(parent, {:server_accept_failed, err})
        end
      end)

    {port, server_pid}
  end

  defp handle_one_h2_connection(sock, parent, opts) do
    # Read the preface (24 bytes, raw).
    {:ok, _preface} = recv_exactly(sock, byte_size(@h2_preface))
    # Read frames until we see the client's SETTINGS frame.
    case read_until_settings(sock, H2FrameRouter.new()) do
      {:ok, _peer_settings_kw} ->
        # Send our (server) SETTINGS frame with explicit values so the
        # holder's peer_max_concurrent_streams is observable.
        settings_payload =
          <<0x3::16, 50::32, 0x4::16, 65_535::32>>

        settings_frame = encode_frame(0x4, 0, 0, settings_payload)

        # Optionally batch a connection-level WINDOW_UPDATE(0, grant) into the
        # SAME write as SETTINGS — the CloudFront/Cloudflare behaviour that the
        # connector must recover (otherwise the grant is discarded and the
        # connection send window stays pinned at the 65 535 default).
        first_write =
          case Keyword.get(opts, :conn_window_grant, 0) do
            grant when grant > 0 ->
              settings_frame <> encode_frame(0x8, 0, 0, <<0::1, grant::31>>)

            _ ->
              settings_frame
          end

        :gen_tcp.send(sock, first_write)

        # ACK the client's SETTINGS.
        ack_frame = encode_frame(0x4, 0x1, 0, <<>>)
        :gen_tcp.send(sock, ack_frame)

        send(parent, {:h2_handshake_done, sock, self()})
        # Block forever (test will close the socket via holder lifecycle).
        Process.sleep(:infinity)

      err ->
        send(parent, {:h2_handshake_failed, err})
    end
  end

  defp recv_exactly(sock, n), do: :gen_tcp.recv(sock, n, 2_000)

  defp read_until_settings(sock, router) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(router, bytes) do
          {:ok, frames, new_router} ->
            case Enum.find(frames, &match?({:settings, false, _}, &1)) do
              {:settings, false, kw} -> {:ok, kw}
              nil -> read_until_settings(sock, new_router)
            end

          err ->
            err
        end

      err ->
        err
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  ## ── tests ──────────────────────────────────────────────────────────────

  test "acquire/5 connects, completes H2 handshake, registers holder" do
    {port, _server_pid} = start_minimal_h2_server()

    {:ok, holder} =
      H2ConnectionHolder.acquire("test-tenant", "127.0.0.1", port, :http,
        connect_timeout_ms: 2_000,
        handshake_timeout_ms: 2_000
      )

    assert is_pid(holder)
    assert Process.alive?(holder)

    # Holder should reflect the peer's advertised SETTINGS.
    {:ok, %{open_streams: 0, max_streams: 50, draining?: false}} =
      H2ConnectionHolder.capacity(holder)

    # Registry should now have an entry under the key.
    entries =
      Registry.lookup(H2HolderRegistry, {"test-tenant", "127.0.0.1", port, :http, false, nil, 0})

    assert length(entries) == 1
    assert {^holder, _} = List.first(entries)
  end

  test "second acquire/5 with same key returns the same holder" do
    {port, _server_pid} = start_minimal_h2_server()

    {:ok, h1} =
      H2ConnectionHolder.acquire("test-tenant", "127.0.0.1", port, :http,
        connect_timeout_ms: 2_000,
        handshake_timeout_ms: 2_000
      )

    {:ok, h2} =
      H2ConnectionHolder.acquire("test-tenant", "127.0.0.1", port, :http,
        connect_timeout_ms: 2_000,
        handshake_timeout_ms: 2_000
      )

    assert h1 == h2
  end

  test "different tenants get different holders even for the same upstream" do
    {port, _server_a} = start_minimal_h2_server()
    {port_b, _server_b} = start_minimal_h2_server()

    {:ok, h_a} =
      H2ConnectionHolder.acquire("tenant-a", "127.0.0.1", port, :http,
        connect_timeout_ms: 2_000,
        handshake_timeout_ms: 2_000
      )

    {:ok, h_b} =
      H2ConnectionHolder.acquire("tenant-b", "127.0.0.1", port_b, :http,
        connect_timeout_ms: 2_000,
        handshake_timeout_ms: 2_000
      )

    assert h_a != h_b
  end

  describe "holder_key/5" do
    test "a reverse site's own upstream is keyed on the site" do
      opts = [reverse_trusted?: true, reverse_site_id: "site-a", generation: 0]

      assert H2ConnectionHolder.holder_key("t", "origin", 443, :https, opts) ==
               {"t", "origin", 443, :https, {:site, "site-a"}, nil, 0}

      refute H2ConnectionHolder.holder_key("t", "origin", 443, :https, opts) ==
               H2ConnectionHolder.holder_key(
                 "t",
                 "origin",
                 443,
                 :https,
                 Keyword.put(opts, :reverse_site_id, "site-b")
               )
    end

    test "a site id on an untrusted dial is ignored, and a trusted dial without one keeps true" do
      assert {_, _, _, _, false, nil, 0} =
               H2ConnectionHolder.holder_key("t", "origin", 443, :https,
                 reverse_site_id: "site-a",
                 generation: 0
               )

      assert {_, _, _, _, true, nil, 0} =
               H2ConnectionHolder.holder_key("t", "origin", 443, :https,
                 reverse_trusted?: true,
                 generation: 0
               )
    end
  end

  ## ── handshake connection-window grant recovery ──────────────────────────
  #
  # CloudFront/Cloudflare grant a large connection send window by batching a
  # connection-level WINDOW_UPDATE(0, N) into the same write as their SETTINGS
  # frame. The connector must recover it; otherwise the send window stays at
  # the 65 535 default and any request body larger than that deadlocks with its
  # final END_STREAM frame buffered forever.

  test "open/4 recovers a connection WINDOW_UPDATE the peer batches with SETTINGS" do
    grant = 1_000_000
    {port, _server} = start_minimal_h2_server(conn_window_grant: grant)

    # W8.5: the post-SETTINGS WINDOW_UPDATE now rides `trailing` (replayed
    # through the holder's normal frame handling at init) instead of being
    # pre-summed into the extra-credit slot — see "acquire/5 applies the
    # recovered grant" below for the end-to-end crediting assertion.
    assert {:ok, socket, _peer_settings, 0, trailing, _leftover, _tcp_us} =
             H2Connector.open("127.0.0.1", port, :http,
               connect_timeout_ms: 2_000,
               handshake_timeout_ms: 2_000
             )

    assert {:window_update, 0, grant} in trailing

    :gen_tcp.close(socket)
  end

  test "open/4 reports no extra window when SETTINGS arrives without a WINDOW_UPDATE" do
    {port, _server} = start_minimal_h2_server()

    assert {:ok, socket, _peer_settings, 0, trailing, _leftover, _tcp_us} =
             H2Connector.open("127.0.0.1", port, :http,
               connect_timeout_ms: 2_000,
               handshake_timeout_ms: 2_000
             )

    refute Enum.any?(trailing, &match?({:window_update, 0, _}, &1))

    :gen_tcp.close(socket)
  end

  test "acquire/5 applies the recovered grant to the connection send window" do
    grant = 1_000_000
    {port, _server} = start_minimal_h2_server(conn_window_grant: grant)

    {:ok, holder} =
      H2ConnectionHolder.acquire("test-tenant", "127.0.0.1", port, :http,
        connect_timeout_ms: 2_000,
        handshake_timeout_ms: 2_000
      )

    # Without recovery this would be the bare 65 535 default — the deadlock
    # condition for any request body exceeding it.
    state = :sys.get_state(holder)
    assert state.flow.connection_send == 65_535 + grant
  end

  ## ── a call's deadline ─────────────────────────────────────────────────

  test "a caller with a deadline waits behind another's dial no longer than the time left" do
    # Accepts and never answers the preface: the first caller's dial holds
    # the coordinator for its handshake timeout.
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    parent = self()

    stalled =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        send(parent, :accepted)

        receive do
          :never -> sock
        end
      end)

    opts = [connect_timeout_ms: 3_000, handshake_timeout_ms: 3_000]

    first =
      Task.async(fn ->
        H2ConnectionHolder.acquire("deadline-tenant", "127.0.0.1", port, :http, opts)
      end)

    assert_receive :accepted, 2_000

    started = System.monotonic_time(:millisecond)

    assert {:error, :acquire_timeout} =
             H2ConnectionHolder.acquire(
               "deadline-tenant",
               "127.0.0.1",
               port,
               :http,
               [deadline: started + 300] ++ opts
             )

    waited = System.monotonic_time(:millisecond) - started
    assert waited >= 250 and waited < 1_500

    Task.shutdown(first, :brutal_kill)
    Process.exit(stalled, :kill)
  end

  ## ── W4.2: coordinator idle-terminate generation guard ────────────────────

  test "a superseded idle_terminate is ignored; only the current-gen one stops" do
    # A fired-but-superseded idle timer (its message already in the mailbox when
    # a fresh acquire re-armed) must NOT stop the coordinator — otherwise queued
    # callers' GenServer.call exits :normal and crashes the codec.
    key = {"gen-guard", "127.0.0.1", :rand.uniform(60_000) + 1, :http, false, nil, 0}
    {:ok, pid} = H2AcquireCoordinator.start_link(key: key)
    gen = :sys.get_state(pid).idle_gen

    # stale-gen message → ignored, coordinator stays alive
    send(pid, {:idle_terminate, gen - 1})
    Process.sleep(30)
    assert Process.alive?(pid)

    # current-gen message → orderly stop
    ref = Process.monitor(pid)
    send(pid, {:idle_terminate, gen})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
  end
end
