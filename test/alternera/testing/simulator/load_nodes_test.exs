defmodule Alternera.Testing.Simulator.LoadNodesTest do
  @moduledoc """
  A run with load nodes, as far as one node can show it: the cluster's group
  of load nodes, the shares, the run's login and the common start.

  async: false: starts the forward listener, whose port is global, changes
  the node's role in the application environment, and the run, the proxy and
  the recorder are processes of the application, which reach the test's data
  in shared sandbox mode only.
  """
  use ExUnit.Case, async: false

  import Alternera.ReverseProxyTestHelpers
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers

  alias Alternera.NodeRole
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Registry, as: Runs

  @moduletag timeout: 60_000
  @scope Alternera.Testing.Simulator.Nodes

  setup do
    checkout_proxy_repos!()
    %{port: port} = start_forward_proxy!()
    upstream = start_upstream!()
    ctx = simulating(%{mask_headers: [], mask_query_params: [], mask_body_patterns: []})
    Map.merge(ctx, %{port: port, upstream: upstream, url: "http://127.0.0.1:#{upstream.port}"})
  end

  # This node as the cluster's one load node, for as long as the test runs:
  # the group's member is a process of the test's.
  defp as_load_node do
    member = spawn_link(fn -> Process.sleep(:infinity) end)
    :ok = :pg.join(@scope, :load_nodes, member)

    on_exit(fn ->
      Process.exit(member, :kill)
    end)

    assert Runs.load_nodes() == [node()]
  end

  test "with no load node the run is sent from its own node", ctx do
    assert Simulator.load_nodes() == []
    saved = saved_request(ctx, ctx.url <> "/orders")

    {_run, result} =
      run_to_end!(ctx, %{send_rows: [send_row(saved)], rest_mock_ids: [mock(ctx).id]})

    assert result.status == :finished
    assert %{"sent" => 10, "sent_from" => [from]} = result.totals

    assert from == %{
             "node" => to_string(node()),
             "load_node" => false,
             "sent" => 10,
             "lost_at_s" => nil
           }
  end

  test "a load node sends the run: a login good from its machine, a start a little ahead", ctx do
    as_load_node()
    assert Simulator.load_nodes() == [to_string(node())]
    saved = saved_request(ctx, ctx.url <> "/orders")

    {_run, result} =
      run_to_end!(ctx, %{send_rows: [send_row(saved)], rest_mock_ids: [mock(ctx).id]})

    assert result.status == :finished
    assert %{"sent" => 10, "failed" => 0, "not_sent" => 0, "sent_from" => [from]} = result.totals
    assert %{"sent" => 10, "lost_at_s" => nil} = from
    assert upstream_request_count(ctx.upstream) == 0
  end

  test "a run that is over leaves no sender, loader or connection behind", ctx do
    saved = saved_request(ctx, ctx.url <> "/orders")

    {_run, result} =
      run_to_end!(ctx, %{send_rows: [send_row(saved)], rest_mock_ids: [mock(ctx).id]})

    assert result.status == :finished
    assert left_behind(50) == []
    assert DynamicSupervisor.which_children(Simulator.Supervisor.senders()) == []
  end

  # The sender ends a moment after the run: the processes of a run that are
  # still alive once that moment has passed.
  defp left_behind(tries) do
    modules = [Simulator.Sender, Simulator.Loader, Simulator.Connection]

    alive =
      for pid <- Process.list(),
          {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
          {module, :init, 1} <- [dictionary[:"$initial_call"]],
          module in modules,
          do: {module, pid}

    if alive == [] or tries == 0 do
      alive
    else
      Process.sleep(100)
      left_behind(tries - 1)
    end
  end

  test "a sender that ends on a load node is counted as lost", ctx do
    as_load_node()
    saved = saved_request(ctx, ctx.url <> "/orders")

    run =
      start_run!(ctx, %{
        duration_seconds: 60,
        send_rows: [send_row(saved, %{"rate" => 1, "per" => "second"})],
        rest_mock_ids: [mock(ctx).id]
      })

    :ok = Simulator.subscribe(run.id)

    [{_, sender, _, _}] =
      DynamicSupervisor.which_children(Simulator.Supervisor.senders())

    Process.exit(sender, :kill)
    result = await_end(run)

    # The one sender here is on the run's own node, so the run fails; with
    # another share left it would go on.
    assert result.status == :failing
    assert result.stop_reason =~ "sender failed"
  end

  describe "on a load node" do
    setup do
      Application.put_env(:alternera, :node_role, :load)
      on_exit(fn -> Application.delete_env(:alternera, :node_role) end)
      assert NodeRole.load?()
      :ok
    end

    test "no run starts", ctx do
      saved = saved_request(ctx, ctx.url)
      simulation = simulation(ctx, %{send_rows: [send_row(saved)]})
      assert {:error, [message]} = Simulator.start(simulation, ctx.developer)
      assert message =~ "only sends simulated requests"
    end

    test "no window is copied", ctx do
      simulation = simulation(ctx, %{send_rows: [send_row(saved_request(ctx, ctx.url))]})
      to = DateTime.utc_now()

      assert {:error, [message]} =
               Simulator.Recording.copy(
                 simulation,
                 DateTime.add(to, -60, :second),
                 to,
                 ctx.developer
               )

      assert message =~ "only sends simulated requests"
    end

    test "the node is not one a run's calls arrive at" do
      refute node() in Runs.nodes()
    end
  end

  test "a trace is refused when its door's node does not take it" do
    assert {:error, message} =
             Runs.expect(Ecto.UUID.generate(), %{
               trace_id: Ecto.UUID.generate(),
               row: "s",
               door: :"gone@127.0.0.1"
             })

    assert message =~ "gone@127.0.0.1"
  end
end
