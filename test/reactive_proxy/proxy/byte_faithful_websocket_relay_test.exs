defmodule ReactiveProxy.Proxy.ByteFaithfulWebSocketRelayTest do
  @moduledoc """
  Spec § 021-implement-a-byte FR-019g/h/i/j — unit tests for the byte-
  faithful WebSocket relay handoff.

  This is the smallest contract the relay must satisfy:

    1. `relay/3` runs a bidirectional raw-byte copy between an inbound
       and an upstream socket until either side closes, then returns
       `{:ok, summary}` with byte counters per direction and the close
       reason.
    2. Backpressure: if one side stops reading, `:gen_tcp.send` /
       `:ssl.send` on that side blocks (TCP-level), and the relay does
       NOT buffer the other side's bytes in an unbounded queue.
    3. Half-close: when one socket sends FIN, the other socket is
       closed too — but only after any in-flight bytes from the
       FIN'd side have been drained to the peer.
    4. The relay does not interpret WebSocket frames — it copies bytes.
       A garbled frame from the client is still copied verbatim.

  Compile-time signal that the module is missing IS the RED state for
  T070; once `ByteFaithfulWebSocketRelay` exists with a `relay/3`
  signature, the implementation tests below pin down behaviour.

  Behaviour-level tests (frame echoes, compression, close handshake)
  live in the system test suite; the unit tests here are for the I/O
  contract only.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.ByteFaithfulWebSocketRelay

  describe "relay/3 module surface" do
    test "module exists and exports relay/3" do
      # Once T072 lands, this becomes a real assertion. Until then the
      # MatchError on `function_exported?` returning false is the RED
      # signal — the helper module hasn't been implemented yet.
      assert Code.ensure_loaded?(ByteFaithfulWebSocketRelay),
             "ByteFaithfulWebSocketRelay module not yet implemented (T072)"

      assert function_exported?(ByteFaithfulWebSocketRelay, :relay, 3),
             "ByteFaithfulWebSocketRelay.relay/3 must be exported once T072 lands"
    end
  end

  describe "relay/3 over a pair of in-process TCP sockets" do
    setup do
      # Two listening sockets, two connected pairs — one represents the
      # inbound (proxy ⇄ client) leg, the other the upstream (proxy ⇄
      # server) leg. The "proxy" side of each is what relay/3 owns.
      {inbound_proxy_side, inbound_peer_side} = socket_pair()
      {upstream_proxy_side, upstream_peer_side} = socket_pair()

      on_exit(fn ->
        Enum.each(
          [inbound_proxy_side, inbound_peer_side, upstream_proxy_side, upstream_peer_side],
          &safe_close/1
        )
      end)

      %{
        inbound: inbound_proxy_side,
        client: inbound_peer_side,
        upstream: upstream_proxy_side,
        server: upstream_peer_side
      }
    end

    test "copies bytes both directions until client closes", ctx do
      {relay_pid, summary_ref} = start_relay(ctx.inbound, ctx.upstream)

      :ok = :gen_tcp.send(ctx.client, "client-bytes")
      :ok = :gen_tcp.send(ctx.server, "server-bytes")

      assert {:ok, "client-bytes"} = :gen_tcp.recv(ctx.server, 12, 1_000)
      assert {:ok, "server-bytes"} = :gen_tcp.recv(ctx.client, 12, 1_000)

      :ok = :gen_tcp.close(ctx.client)

      summary = await_relay(relay_pid, summary_ref, 5_000)
      assert summary.bytes_client_to_upstream >= 12
      assert summary.bytes_upstream_to_client >= 12
      assert summary.close_reason in [:client_close, :half_close]
    end

    test "upstream-initiated close tears down both legs", ctx do
      {relay_pid, summary_ref} = start_relay(ctx.inbound, ctx.upstream)

      :ok = :gen_tcp.send(ctx.client, "ping")
      assert {:ok, "ping"} = :gen_tcp.recv(ctx.server, 4, 1_000)

      :ok = :gen_tcp.close(ctx.server)

      summary = await_relay(relay_pid, summary_ref, 5_000)
      assert summary.close_reason in [:upstream_close, :half_close]
    end

    test "does not interpret payload bytes (raw copy)", ctx do
      {relay_pid, summary_ref} = start_relay(ctx.inbound, ctx.upstream)

      # A byte sequence that is NOT a valid WebSocket frame — the relay
      # must still copy it verbatim because it's just bytes.
      garbage = <<0xFF, 0x00, 0xAB, 0xCD, 0xEF>>
      :ok = :gen_tcp.send(ctx.client, garbage)

      assert {:ok, ^garbage} = :gen_tcp.recv(ctx.server, byte_size(garbage), 1_000)

      :ok = :gen_tcp.close(ctx.client)
      _ = await_relay(relay_pid, summary_ref, 5_000)
    end
  end

  # The relay must be called from the process that currently owns both
  # sockets (so it can `controlling_process` them to its sub-processes).
  # This helper spawns a relay-runner process, transfers the sockets to
  # it, then invokes `relay/3` inside it.
  defp start_relay(inbound, upstream) do
    test_pid = self()
    ref = make_ref()

    relay_pid =
      spawn(fn ->
        receive do
          {:run, in_sock, up_sock, reply_ref} ->
            result = ByteFaithfulWebSocketRelay.relay(in_sock, up_sock, [])
            send(test_pid, {reply_ref, result})
        after
          5_000 -> :ok
        end
      end)

    :ok = :gen_tcp.controlling_process(inbound, relay_pid)
    :ok = :gen_tcp.controlling_process(upstream, relay_pid)
    send(relay_pid, {:run, inbound, upstream, ref})
    {relay_pid, ref}
  end

  defp await_relay(_relay_pid, ref, timeout) do
    receive do
      {^ref, {:ok, summary}} -> summary
      {^ref, other} -> flunk("relay returned #{inspect(other)}")
    after
      timeout -> flunk("relay did not return within #{timeout}ms")
    end
  end

  defp socket_pair do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, {:active, false}, {:reuseaddr, true}])
    {:ok, port} = :inet.port(listen)

    parent = self()
    ref = make_ref()

    # The accept process must transfer ownership to the test before
    # exiting, otherwise the accepted socket is closed when its
    # controlling process dies. Keep the helper alive until the test
    # signals it has taken ownership.
    helper =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listen, 5_000)
        :ok = :gen_tcp.controlling_process(sock, parent)
        send(parent, {ref, sock})
        # Stay alive until released so OTP doesn't reap the socket
        # before the test calls `controlling_process` from its end.
        receive do
          :release -> :ok
        after
          10_000 -> :ok
        end
      end)

    {:ok, client_side} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, {:active, false}], 5_000)

    server_side =
      receive do
        {^ref, sock} -> sock
      after
        5_000 -> raise "socket pair accept timed out"
      end

    send(helper, :release)
    :gen_tcp.close(listen)
    {server_side, client_side}
  end

  defp safe_close(sock) do
    try do
      :gen_tcp.close(sock)
    catch
      _, _ -> :ok
    end
  end
end
