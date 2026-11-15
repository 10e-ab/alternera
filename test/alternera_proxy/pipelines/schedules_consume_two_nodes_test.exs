defmodule AlterneraProxy.Pipelines.SchedulesConsumeTwoNodesTest do
  @moduledoc """
  A spread consume schedule over two nodes: each of two real BEAM peers on
  the test database runs the schedule's runner with its share of the
  slots (`Coordinator.share/3`), against one queue. Every message is run
  and acked exactly once, both nodes take part, and the schedule's state
  adds both nodes' counts.

  The queue is `Plugin.Test.MemorySource`, an agent on this node
  registered with `:global`, which hides a received message for its hold
  as a broker does, so the peers reach it as two consumers reach one
  broker. The runs' forward call is `ScheduleConsumerPeer`, which answers
  200. What the tenant does here is committed (outside the sandbox),
  because the peers have to read it.
  """

  # async: false — turns this VM into a distributed node with :net_kernel.
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.ScheduleConsumerPeer
  alias AlterneraProxy.Pipelines.Schedules.Coordinator
  alias AlterneraProxy.Pipelines.Schedules.Runner
  alias AlterneraProxy.Plugin.Test.MemorySource
  alias AlterneraProxy.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag timeout: 120_000

  @messages 60

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      name = :"consume_two_nodes_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  test "a spread consumer on two nodes acks every message exactly once" do
    peers = [start_peer(), start_peer()]
    queue = "two-nodes-#{System.unique_integer([:positive])}"
    {:ok, _queue} = MemorySource.start_queue(queue)
    :yes = :global.register_name(ScheduleConsumerPeer, self())
    on_exit(fn -> :global.unregister_name(ScheduleConsumerPeer) end)

    Sandbox.unboxed_run(Repo, fn ->
      tenant = create_tenant()

      try do
        schedule = consumer(tenant, queue)
        members = Enum.sort(peers)
        shares = Map.new(members, &{&1, Coordinator.share(schedule, members, &1)})
        assert Enum.sum(Map.values(shares)) == schedule.max_parallel
        assert Enum.all?(Map.values(shares), &(&1 > 0))

        runners =
          for peer <- peers do
            pid = :erpc.call(peer, ScheduleConsumerPeer, :start_runner, [schedule, shares[peer]])
            {peer, pid}
          end

        ids = for n <- 1..@messages, do: MemorySource.push(queue, ~s({"n": #{n}}))

        ran = collect_runs(MapSet.new(ids), [])

        await(fn -> length(MemorySource.settled(queue)) == @messages end)

        for {_peer, pid} <- runners do
          ref = Process.monitor(pid)
          Runner.stop(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 30_000
        end

        # Each message ran once, and was acked once.
        assert Enum.sort(Enum.map(ran, &elem(&1, 0))) == Enum.sort(ids)
        refute_received {:ran, _id, _node}

        settled = MemorySource.settled(queue)
        assert Enum.sort(Enum.map(settled, &elem(&1, 0))) == Enum.sort(ids)
        assert Enum.all?(settled, &match?({_id, :ack}, &1))
        assert MemorySource.pending(queue) == []
        assert MemorySource.rejected(queue) == []

        # Both nodes ran some of them.
        assert ran |> Enum.map(&elem(&1, 1)) |> MapSet.new() == MapSet.new(peers)

        # Both nodes' counts add up in the one state row.
        assert {received, acked, retried, rejected} = counts(schedule.id)
        assert {received, acked, retried, rejected} == {@messages, @messages, 0, 0}
      after
        forget(tenant)
      end
    end)
  end

  defp consumer(tenant, queue) do
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "work #{System.unique_integer([:positive])}",
        host_pattern: "queue.invalid",
        enabled: true,
        private: true,
        before: [],
        implementation: [
          %{"id" => "return", "plugin" => "return", "settings" => %{"value" => "ok"}}
        ],
        after: []
      })

    Schedule
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "c#{System.unique_integer([:positive])}",
        pipeline_id: pipeline.id,
        proxy_user_id: user.id,
        mode: :consume,
        source: "memory_queue",
        source_settings: %{"queue" => queue},
        placement: :spread,
        max_parallel: 4,
        record_runs: false
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  # The runs the peers report, until every message ran; a run of a message
  # that already ran is kept, so the assertion after shows it.
  defp collect_runs(left, ran) do
    if MapSet.size(left) == 0 do
      ran
    else
      receive do
        {:ran, id, node} -> collect_runs(MapSet.delete(left, id), [{id, node} | ran])
      after
        30_000 -> flunk("#{MapSet.size(left)} messages never ran")
      end
    end
  end

  defp counts(schedule_id) do
    %{rows: [row]} =
      Repo.query!(
        "SELECT received, acked, retried, rejected FROM pipeline_schedule_states " <>
          "WHERE schedule_id = $1",
        [Ecto.UUID.dump!(schedule_id)]
      )

    List.to_tuple(row)
  end

  defp await(check, attempts \\ 1_000) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("never got there")
      true -> Process.sleep(10) && await(check, attempts - 1)
    end
  end

  # Committed rows: a test counting every user of the database would see them.
  defp forget(tenant) do
    id = Ecto.UUID.dump!(tenant.id)

    for table <-
          ~w(pipeline_schedule_states pipeline_schedules pipelines_versions pipelines proxy_users) do
      Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [id])
    end

    Repo.query!("DELETE FROM tenants_versions WHERE version_source_id = $1", [id])
    Repo.query!("DELETE FROM tenants WHERE id = $1", [id])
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
    env = Application.get_all_env(:alternera_proxy)
    :ok = :erpc.call(node, ScheduleConsumerPeer, :boot, [node(), env], 60_000)
    node
  end
end
