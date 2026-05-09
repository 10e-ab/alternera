defmodule ReactiveProxy.Proxy.Streaming.H2AcquireTest do
  # T045g: Registry+DynamicSupervisor wiring + acquire/5 connect dance.
  #
  # Spins up a minimal raw H2 server in-process (TCP loopback) that
  # speaks just enough of the protocol to complete preface + SETTINGS
  # exchange. Verifies that acquire/5 connects, registers the holder
  # under the upstream key, and that a second acquire returns the same
  # holder.
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.{
    H2ConnectionHolder,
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

  defp start_minimal_h2_server do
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
            handle_one_h2_connection(sock, parent)

          err ->
            send(parent, {:server_accept_failed, err})
        end
      end)

    {port, server_pid}
  end

  defp handle_one_h2_connection(sock, parent) do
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
        :gen_tcp.send(sock, settings_frame)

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
    entries = Registry.lookup(H2HolderRegistry, {"test-tenant", "127.0.0.1", port, :http})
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
end
