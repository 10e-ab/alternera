defmodule Alternera.Proxy.Streaming.H1PoolForwarderTrackerTouchTest do
  @moduledoc """
  A response body the forwarder is relaying must keep its ConnectionTracker
  row fresh. The body does not go through the forwarder's `send_inbound/2`
  (which touches the row): `H1Connection.recv_body_to/4` is handed the client
  socket and writes to it itself. So the last touch was the response HEAD,
  and `cleanup_stale/0` hard-killed any download or event stream that ran
  longer than `connection_idle_timeout_s` (300 s), however fast it was moving.

  Same shape as `ConnectTunnelTrackerTouchTest`: a forwarder process whose
  Logger metadata carries the tracked `con_id`, exactly as the accept-worker
  handler spawn stamps it, and a row back-dated past the stale threshold in
  the middle of the body.
  """

  # async: false — ConnectionTracker is a single named ETS table.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.Streaming.H1PoolForwarder

  @table :proxy_connections

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    ConnectionTracker.init_table()
    :ok
  end

  # Both legs of `recv_response_body_with_capture/6`: with a recording the
  # touch rides on the capture tee, without one it is the only tee there is.
  for {label, head, auth_info} <- [
        {"content-length, recorded",
         "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n", nil},
        {"close-delimited, recorded", "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", nil},
        {"content-length, unrecorded",
         "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n",
         %{record_exchange: false}}
      ] do
    test "a #{label} body in flight refreshes last_activity and survives the stale sweep" do
      test_pid = self()
      upstream_port = start_two_part_upstream(unquote(head), "first", "later", test_pid)
      conn_id = :erlang.unique_integer([:positive])
      {client, forwarder} = start_tracked_forwarder(conn_id, unquote(Macro.escape(auth_info)))

      :ok =
        :gen_tcp.send(
          client,
          "GET /slow HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      # Head and first half of the body have reached the client; the upstream
      # is now holding the rest back.
      assert recv_until(client, "first") =~ "200 OK"

      # Back-date the row past the stale threshold, as if the body had been
      # running for longer than the idle timeout.
      stale_at = :os.system_time(:second) - 10_000
      [{^conn_id, pid, _last, type, target}] = :ets.lookup(@table, conn_id)
      :ets.insert(@table, {conn_id, pid, stale_at, type, target})

      assert_receive {:upstream_waiting, upstream}, 2_000
      send(upstream, :send_rest)
      assert recv_until(client, "later") =~ "later"

      # The tee touches the row AFTER writing the chunk to the client, so the
      # client can see "later" a moment before the touch lands.
      after_body = await_touch(conn_id, stale_at)
      assert after_body > stale_at, "relayed body bytes did not touch the tracker row"

      ConnectionTracker.cleanup_stale()
      assert Process.alive?(forwarder) or forwarder_finished?()

      send(upstream, :close)
      # The client reads to the end of the response and closes, so the
      # forwarder's lingering close (`LingeringClose`) ends at once instead of
      # draining its quiet window.
      :ok = recv_to_close(client)
      :ok = :gen_tcp.close(client)
      assert_receive {:forwarder_done, _}, 3_000
      ConnectionTracker.unregister(conn_id)
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  # Polls the row's last_activity until it moves past `stale_at` or 1 s
  # passes; returns the last value read either way.
  defp await_touch(conn_id, stale_at, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 1_000
    {:ok, %{last_activity: last}} = ConnectionTracker.get_info(conn_id)

    if last > stale_at or System.monotonic_time(:millisecond) > deadline do
      last
    else
      Process.sleep(10)
      await_touch(conn_id, stale_at, deadline)
    end
  end

  # Upstream that answers with `head <> first`, tells the test it is waiting,
  # and sends `rest` only when told to.
  defp start_two_part_upstream(head, first, rest, test_pid) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)
      :ok = :gen_tcp.send(sock, head <> first)
      send(test_pid, {:upstream_waiting, self()})

      receive do
        :send_rest -> :gen_tcp.send(sock, rest)
      after
        5_000 -> :ok
      end

      receive do
        :close -> :ok
      after
        5_000 -> :ok
      end

      :gen_tcp.close(sock)
      :gen_tcp.close(listener)
    end)

    port
  end

  defp start_tracked_forwarder(conn_id, auth_info) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    test_pid = self()

    forwarder =
      spawn(fn ->
        Logger.metadata(con_id: conn_id)
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        :gen_tcp.close(listener)

        result =
          H1PoolForwarder.handle_connection(sock,
            tenant_id: "h1pf-touch-#{conn_id}",
            upstream_scheme: :http,
            auth_info: auth_info
          )

        send(test_pid, {:forwarder_done, result})
      end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    ConnectionTracker.register(conn_id, forwarder)
    ConnectionTracker.set_type(conn_id, :http)
    {client, forwarder}
  end

  defp forwarder_finished? do
    receive do
      {:forwarder_done, _} = msg ->
        send(self(), msg)
        true
    after
      0 -> false
    end
  end

  defp recv_to_close(sock) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, _bytes} -> recv_to_close(sock)
      {:error, :closed} -> :ok
    end
  end

  defp recv_until(sock, marker, acc \\ <<>>) do
    if String.contains?(acc, marker) do
      acc
    else
      case :gen_tcp.recv(sock, 0, 3_000) do
        {:ok, bytes} ->
          recv_until(sock, marker, acc <> bytes)

        {:error, reason} ->
          flunk("client socket #{inspect(reason)} before #{inspect(marker)}: #{inspect(acc)}")
      end
    end
  end
end
