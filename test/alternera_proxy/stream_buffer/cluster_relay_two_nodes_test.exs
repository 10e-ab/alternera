defmodule AlterneraProxy.StreamBuffer.ClusterRelayTwoNodesTest do
  @moduledoc """
  Two real BEAM nodes running a `StreamBuffer` and a relay each, which is the
  only way to see what crosses the wire. The peers run those processes and
  nothing else of the application.
  """

  # async: false — turns this VM into a distributed node with :net_kernel.
  use ExUnit.Case, async: false

  alias AlterneraProxy.StreamBuffer

  @stream :http_exchanges_tenant_two_nodes
  @aggregate :metrics_snapshots_tenant_two_nodes

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      # Long names on loopback: a short name needs the machine's hostname to
      # resolve, which CI and a laptop do not promise.
      name = :"cluster_relay_test_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  setup do
    proxy_node = start_peer()
    ui_node = start_peer()
    %{proxy_node: proxy_node, ui_node: ui_node}
  end

  test "a batch reaches a watcher on the other node", %{proxy_node: proxy, ui_node: ui} do
    watch(ui, self(), [@stream])
    await_watched(proxy, @stream, true)

    add_message(proxy, @stream, :from_the_other_node)

    assert_receive {:stream_batch, @stream, %{messages: [:from_the_other_node]}}, 2_000
  end

  test "with no watcher anywhere a producer's stream stays closed", %{proxy_node: proxy} do
    refute :erpc.call(proxy, StreamBuffer, :watched?, [@stream])
  end

  test "the last watcher leaving closes the stream on the other node",
       %{proxy_node: proxy, ui_node: ui} do
    watcher = spawn_watcher(ui, [@stream])
    await_watched(proxy, @stream, true)

    :erpc.call(ui, Process, :exit, [watcher, :kill])

    await_watched(proxy, @stream, false)
  end

  test "pausing closes the stream on the other node", %{proxy_node: proxy, ui_node: ui} do
    watcher = spawn_watcher(ui, [@stream])
    await_watched(proxy, @stream, true)

    :ok = :erpc.call(ui, StreamBuffer, :update_pause_state, [watcher, @stream, true])

    await_watched(proxy, @stream, false)
  end

  test "a node's own aggregates stay on it", %{proxy_node: proxy, ui_node: ui} do
    spawn_watcher(ui, [@aggregate])

    Process.sleep(200)

    refute :erpc.call(proxy, StreamBuffer, :watched?, [@aggregate])
  end

  defp start_peer do
    {:ok, peer, node} =
      :peer.start_link(%{
        name: :peer.random_name(),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    Node.connect(node)

    :erpc.call(node, AlterneraProxy.StreamRelayPeer, :boot, [node()])
    node
  end

  defp watch(node, pid, streams) do
    :ok = :erpc.call(node, StreamBuffer, :subscribe, [streams, pid])
  end

  # A watcher living on the peer, so that it can be paused and killed there.
  defp spawn_watcher(node, streams) do
    pid = Node.spawn(node, Process, :sleep, [:infinity])
    watch(node, pid, streams)
    pid
  end

  defp add_message(node, stream, message) do
    :erpc.call(node, StreamBuffer, :add_message, [stream, message, %{tenant_id: "two_nodes"}])
  end

  defp await_watched(node, stream, expected, attempts \\ 200) do
    cond do
      :erpc.call(node, StreamBuffer, :watched?, [stream]) == expected ->
        :ok

      attempts == 0 ->
        flunk("#{stream} never became watched?=#{expected} on #{node}")

      true ->
        Process.sleep(10)
        await_watched(node, stream, expected, attempts - 1)
    end
  end
end
