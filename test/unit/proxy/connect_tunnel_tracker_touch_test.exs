defmodule AlterneraProxy.Proxy.ConnectTunnelTrackerTouchTest do
  @moduledoc """
  The blind CONNECT tunnel (`Connect.tunnel_data/5`) must refresh its
  ConnectionTracker row as bytes move. Before it did, `cleanup_stale/0`
  hard-killed every passthrough tunnel `connection_idle_timeout_s` after
  protocol detection regardless of traffic — the tunnel's own (longer) idle
  timeout was unreachable.

  Drives the public `tunnel_data/5` over two loopback socket pairs owned by a
  tunnel process whose Logger metadata carries the tracked `con_id`, exactly
  as the accept-worker handler spawn stamps it.
  """

  # async: false — ConnectionTracker is a single named ETS table.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Connect
  alias AlterneraProxy.Proxy.ConnectionTracker

  @table :proxy_connections

  setup do
    ConnectionTracker.init_table()
    :ok
  end

  test "relayed bytes refresh last_activity so the stale sweep spares the tunnel" do
    conn_id = :erlang.unique_integer([:positive])
    {client_far, client_near} = socket_pair()
    {upstream_far, upstream_near} = socket_pair()

    test_pid = self()

    tunnel =
      spawn(fn ->
        Logger.metadata(con_id: conn_id)

        receive do
          :go -> :ok
        end

        result = Connect.tunnel_data(client_near, upstream_near, nil, nil, nil)
        send(test_pid, {:tunnel_done, result})
      end)

    :ok = :gen_tcp.controlling_process(client_near, tunnel)
    :ok = :gen_tcp.controlling_process(upstream_near, tunnel)

    ConnectionTracker.register(conn_id, tunnel)
    ConnectionTracker.set_type(conn_id, :https)

    # Back-date the row past the stale threshold: without a touch from the
    # tunnel, `cleanup_stale/0` would kill it now.
    stale_at = :os.system_time(:second) - 10_000
    [{^conn_id, pid, _last, type, target}] = :ets.lookup(@table, conn_id)
    :ets.insert(@table, {conn_id, pid, stale_at, type, target})

    send(tunnel, :go)

    :ok = :gen_tcp.send(client_far, "client->upstream")
    assert {:ok, "client->upstream"} = :gen_tcp.recv(upstream_far, 0, 2_000)

    assert {:ok, %{last_activity: after_client}} = ConnectionTracker.get_info(conn_id)
    assert after_client > stale_at, "client→upstream bytes did not touch the tracker row"

    # The row survives the sweep now that it carries fresh activity.
    ConnectionTracker.cleanup_stale()
    assert Process.alive?(tunnel)
    assert {:ok, _} = ConnectionTracker.get_info(conn_id)

    # Back-date again and prove the upstream→client direction touches too.
    :ets.insert(@table, {conn_id, pid, stale_at, type, target})
    :ok = :gen_tcp.send(upstream_far, "upstream->client")
    assert {:ok, "upstream->client"} = :gen_tcp.recv(client_far, 0, 2_000)

    assert {:ok, %{last_activity: after_upstream}} = ConnectionTracker.get_info(conn_id)
    assert after_upstream > stale_at, "upstream→client bytes did not touch the tracker row"

    :gen_tcp.close(client_far)
    assert_receive {:tunnel_done, :ok}, 2_000
    :gen_tcp.close(upstream_far)
    ConnectionTracker.unregister(conn_id)
  end

  test "a silent tunnel is still reaped by the stale sweep" do
    conn_id = :erlang.unique_integer([:positive])
    {client_far, client_near} = socket_pair()
    {upstream_far, upstream_near} = socket_pair()

    tunnel =
      spawn(fn ->
        Logger.metadata(con_id: conn_id)

        receive do
          :go -> :ok
        end

        Connect.tunnel_data(client_near, upstream_near, nil, nil, nil)
      end)

    :ok = :gen_tcp.controlling_process(client_near, tunnel)
    :ok = :gen_tcp.controlling_process(upstream_near, tunnel)
    ConnectionTracker.register(conn_id, tunnel)
    ConnectionTracker.set_type(conn_id, :https)
    send(tunnel, :go)

    stale_at = :os.system_time(:second) - 10_000
    [{^conn_id, pid, _last, type, target}] = :ets.lookup(@table, conn_id)
    :ets.insert(@table, {conn_id, pid, stale_at, type, target})

    ref = Process.monitor(tunnel)
    ConnectionTracker.cleanup_stale()

    assert_receive {:DOWN, ^ref, :process, ^tunnel, :timeout}, 2_000
    assert ConnectionTracker.get_info(conn_id) == :not_found

    :gen_tcp.close(client_far)
    :gen_tcp.close(upstream_far)
  end

  # A connected loopback pair: `{far, near}` — the test keeps `far`, the
  # tunnel takes ownership of `near`.
  defp socket_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    {:ok, far} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)
    {:ok, near} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)
    {far, near}
  end
end
