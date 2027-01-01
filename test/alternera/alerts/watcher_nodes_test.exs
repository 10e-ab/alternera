defmodule Alternera.Alerts.WatcherNodesTest do
  @moduledoc """
  The watcher asks every connected node for its call counts. A `:peer`
  node that has the code but does not run Alternera, as a system test's
  node, counts nothing and is no error; one that runs Alternera and lost
  its table is.
  """

  # async: false: turns this VM into a distributed node.
  use Alternera.DataCase, async: false

  import ExUnit.CaptureLog

  alias Alternera.Alerts.{Live, Watcher}
  alias Alternera.CallCounts
  alias Alternera.LogLevelHelpers
  alias Alternera.TestHelpers

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      name = :"watcher_nodes_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  setup do
    tenant = TestHelpers.create_tenant()
    :ok = Live.refresh(tenant.id)
    on_exit(fn -> CallCounts.put_live(tenant.id, nil) end)
    LogLevelHelpers.raise_module_level(Watcher, :error)

    request = fn -> %{method: "GET", path: "/", headers: %{}} end
    :ok = CallCounts.count(tenant.id, "https://a.example/", request, 200, 1_000)

    %{tenant: tenant, peer: start_peer()}
  end

  test "a node that does not run Alternera counts nothing, and is no error", ctx do
    assert :erpc.call(ctx.peer, :ets, :whereis, [:alternera_call_counts]) == :undefined

    log = capture_log(fn -> watch(ctx.tenant) end)

    refute log =~ "#{ctx.peer}"
    assert :erpc.call(ctx.peer, CallCounts, :rule_pipelines, [ctx.tenant.id, "r"]) == %{}
  end

  test "a node that runs Alternera without its table is logged, and left out", ctx do
    # Stands in for the application's supervisor on the peer.
    pid = Node.spawn(ctx.peer, :timer, :sleep, [:infinity])
    true = :erpc.call(ctx.peer, :erlang, :register, [Alternera.Supervisor, pid])

    log = capture_log(fn -> watch(ctx.tenant) end)

    assert log =~ "Reading the call counts of #{ctx.peer} failed"
    assert log =~ "Reading refusals of #{ctx.peer} failed"
    assert log =~ "Reading uninspected of #{ctx.peer} failed"
  end

  # What a tick reads for a tenant; this node's own count is in it.
  defp watch(tenant) do
    {counts, _histograms} = Watcher.gather(tenant.id, CallCounts.minute_now() - 5)
    assert [{{{:host, "a.example"}, nil, _minute}, {1, 0, 0, 0, 0}}] = Map.to_list(counts)
    Watcher.run_once(tenant.id, history: %{usual: %{}, quiet: %{}})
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

    true = Node.connect(node)
    node
  end
end
