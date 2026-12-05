defmodule Alternera.Pipelines.TriggersConsumeTwoNodesTest do
  @moduledoc """
  A spread source trigger over two nodes: each of two real BEAM peers on
  the test database runs the trigger's runner with its share of the
  slots (`Coordinator.share/3`), against one queue. Every message is run
  and acked exactly once, both nodes take part, and the trigger's state
  adds both nodes' counts.

  The queue is `Plugin.Test.MemorySource` (through the test source
  `Alternera.MemoryQueueSource`), an agent on this node
  registered with `:global`, which hides a received message for its hold
  as a broker does, so the peers reach it as two consumers reach one
  broker. The runs' forward call is `TriggerConsumerPeer`, which answers
  200. What the tenant does here is committed (outside the sandbox),
  because the peers have to read it.
  """

  # async: false — turns this VM into a distributed node with :net_kernel.
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.TriggerConsumerPeer
  alias Alternera.Pipelines.Triggers.Coordinator
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Plugin.Test.MemorySource
  alias Alternera.Repo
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
    # The two peers, each started and booted in a second or so, at once.
    # Their settlers do not gather a settle with others for 50 ms, which
    # would hold each run's slot that long.
    env = Keyword.put(Application.get_all_env(:alternera), :trigger_settle_gather_ms, 0)

    peers =
      [Task.async(fn -> start_peer(env) end), Task.async(fn -> start_peer(env) end)]
      |> Enum.map(&Task.await(&1, 65_000))
      |> Enum.map(fn {peer, node} ->
        on_exit(fn -> stop_peer(peer) end)
        node
      end)

    queue = "two-nodes-#{System.unique_integer([:positive])}"
    {:ok, _queue} = MemorySource.start_queue(queue)
    :yes = :global.register_name(TriggerConsumerPeer, self())
    on_exit(fn -> :global.unregister_name(TriggerConsumerPeer) end)

    Sandbox.unboxed_run(Repo, fn ->
      tenant = create_tenant()

      try do
        trigger = consumer(tenant, queue)
        members = Enum.sort(peers)
        shares = Map.new(members, &{&1, Coordinator.share(trigger, members, &1)})
        assert Enum.sum(Map.values(shares)) == trigger.max_parallel
        assert Enum.all?(Map.values(shares), &(&1 > 0))

        runners =
          for peer <- peers do
            pid = :erpc.call(peer, TriggerConsumerPeer, :start_runner, [trigger, shares[peer]])
            {peer, pid}
          end

        ids = for n <- 1..@messages, do: MemorySource.push(queue, ~s({"n": #{n}}))

        ran = collect_runs(MapSet.new(ids), [])

        await(fn -> length(MemorySource.settled(queue)) == @messages end)

        # Both stop at once: each waits out its poll in flight.
        stopping =
          for {_peer, pid} <- runners do
            ref = Process.monitor(pid)
            Runner.stop(pid)
            {pid, ref}
          end

        for {pid, ref} <- stopping do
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
        assert {received, acked, retried, rejected} = counts(trigger.id)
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

    Trigger
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "c#{System.unique_integer([:positive])}",
        pipeline_id: pipeline.id,
        proxy_user_id: user.id,
        mode: :source,
        source: "memory_queue",
        # An empty poll of the in-memory queue waits a second, and a
        # runner's stop waits for the poll in flight: a tenth of that here
        # (`Alternera.MemoryQueueSource`'s `"max_wait_ms"`).
        source_settings: %{"queue" => queue, "max_wait_ms" => 100},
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

  defp counts(trigger_id) do
    %{rows: [row]} =
      Repo.query!(
        "SELECT received, acked, retried, rejected FROM pipeline_trigger_states " <>
          "WHERE trigger_id = $1",
        [Ecto.UUID.dump!(trigger_id)]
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
          ~w(pipeline_trigger_states pipeline_triggers pipelines_versions pipelines proxy_users) do
      Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [id])
    end

    Repo.query!("DELETE FROM tenants_versions WHERE version_source_id = $1", [id])
    Repo.query!("DELETE FROM tenants WHERE id = $1", [id])
  end

  # Started in a task, so not linked (a peer stops when the process that
  # linked it ends): the test stops it on exit (`stop_peer/1`).
  defp start_peer(env) do
    {:ok, peer, node} =
      :peer.start(%{
        name: :peer.random_name(),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    true = Node.connect(node)
    :ok = :erpc.call(node, TriggerConsumerPeer, :boot, [node(), env], 60_000)
    {peer, node}
  end

  defp stop_peer(peer) do
    :peer.stop(peer)
  catch
    :exit, _ -> :ok
  end
end
