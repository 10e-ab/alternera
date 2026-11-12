defmodule AlterneraProxy.Proxy.CallerLimitsNodesTest do
  @moduledoc """
  A usage plan's rate on real BEAM nodes: this one and `:peer` nodes
  running the store ring and `CallerLimits.Rate` and nothing else of the
  application (`AlterneraProxy.Pipelines.CallerLimitsRingPeer`). Each key is
  counted on one owner, so the cluster admits the plan's rate, not the rate
  per node.

  The quota needs no peers: it is summed through the database, and two
  nodes' tables adding up there is `CallerLimits.FlusherTest`'s.
  """

  # async: false — turns this VM into a distributed node.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.LogLevelHelpers
  alias AlterneraProxy.Pipelines.CallerLimitsRingPeer
  alias AlterneraProxy.Pipelines.Store.Ring
  alias AlterneraProxy.Proxy.CallerLimits.Rate
  alias AlterneraProxy.Proxy.CallerLimits.Refusals

  # One an hour with a burst of 20: within a test, exactly 20 pass.
  @limit %{requests: 1, per_seconds: 3600, burst: 20}

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      name = :"caller_limits_nodes_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  for peers <- [1, 2] do
    test "#{peers + 1} nodes admit the burst once per key, wherever its owner is",
         %{tenant: tenant} do
      nodes = [node() | Enum.map(1..unquote(peers), fn _ -> start_peer() end)]
      Enum.each(nodes, &await_members(&1, nodes))

      # A key owned by each node.
      keys = Enum.map(nodes, &key_owned_by(tenant, &1))

      for key <- keys do
        admitted =
          1..600
          |> Task.async_stream(
            fn i -> at(Enum.at(nodes, rem(i, length(nodes))), key) end,
            max_concurrency: 30,
            timeout: 10_000
          )
          |> Enum.count(&match?({:ok, {:ok, _state}}, &1))

        assert admitted == @limit.burst,
               "#{inspect(key)} owned by #{Rate.owner(key)}: #{admitted} admitted"
      end
    end
  end

  test "a stopped owner's keys are counted locally at once, logged once, then by the new owner",
       %{tenant: tenant} do
    a = start_peer()
    b = start_peer()
    nodes = [node(), a, b]
    Enum.each(nodes, &await_members(&1, nodes))
    key = key_owned_by(tenant, b)

    # Two pass at b and are counted there.
    assert {:ok, %{remaining: 19}} = Rate.check_owned(key, @limit)
    assert {:ok, %{remaining: 18}} = Rate.check_owned(key, @limit)

    LogLevelHelpers.raise_module_level(Rate, :warning)
    :peer.stop(Process.get({:peer, b}))
    await_down(b)

    # While `b` is still a member, the call fails and the key is counted
    # here, from a full burst; the next calls skip `b` without waiting.
    log =
      capture_log(fn ->
        {elapsed_us, results} =
          :timer.tc(fn -> for _ <- 1..5, do: Rate.check_owned(key, @limit) end)

        if Rate.owner(key) == b do
          assert elapsed_us < 500_000, "the fallback took #{div(elapsed_us, 1000)} ms"
          assert Enum.all?(results, &match?({:ok, _}, &1))
          assert [{^key, _tat}] = :ets.lookup(Rate.table(), key)
        end
      end)

    assert length(String.split(log, "did not answer")) <= 2,
           "the fallback should be logged once per owner per period:\n#{log}"

    # Once `:pg` drops `b`, the key has a new owner and starts there.
    Enum.each([node(), a], &await_members(&1, [node(), a]))
    assert Rate.owner(key) in [node(), a]
    assert {:ok, _state} = at(a, key)
  end

  test "an owner whose check fails is skipped for 5 s, the key counted here, logged once",
       %{tenant: tenant} do
    b = start_peer()
    nodes = [node(), b]
    Enum.each(nodes, &await_members(&1, nodes))
    key = key_owned_by(tenant, b)

    LogLevelHelpers.raise_module_level(Rate, :warning)

    # Without its rate table, every check on `b` raises; `b` stays a member.
    true = :erpc.call(b, :ets, :delete, [Rate.table()])

    log =
      capture_log(fn ->
        for _ <- 1..5, do: assert({:ok, _state} = Rate.check_owned(key, @limit))
      end)

    assert [_one] = Regex.scan(~r/the rate owner #{b} did not answer/, log)
    refute Rate.reachable?(b)
    assert Rate.remote_owner(key) == nil
    assert [{^key, _tat}] = :ets.lookup(Rate.table(), key)
  end

  test "refusal counts are read from the nodes that count them, not every connected one",
       %{tenant: tenant} do
    # The peer runs no `CallerLimits.Refusals`, as a remote shell does not.
    peer = start_peer()
    assert peer in Node.list()
    assert Refusals.counting_nodes() == [node()]
    LogLevelHelpers.raise_module_level(Refusals, :warning)
    Refusals.record({:refuse, :rate_limited, 1000, []}, {tenant, "site:s", "user:1"})

    log =
      capture_log(fn ->
        assert Refusals.today(tenant, ["user:1"]) == %{"user:1" => 1}
      end)

    refute log =~ "did not give its refusal counts"
  end

  # -- helpers ----------------------------------------------------------------

  defp at(n, key) when n == node(), do: Rate.check_owned(key, @limit)
  defp at(n, key), do: :erpc.call(n, Rate, :check_owned, [key, @limit])

  defp key_owned_by(tenant, owner) do
    1..500
    |> Enum.map(&{tenant, "site:s", "user:#{&1}"})
    |> Enum.find(&(Rate.owner(&1) == owner)) || flunk("no key lands on #{owner}")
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
    :ok = :erpc.call(node, CallerLimitsRingPeer, :boot, [node()])
    Process.put({:peer, node}, peer)
    node
  end

  defp await_members(n, expected, attempts \\ 200) do
    members = if n == node(), do: Ring.members(), else: :erpc.call(n, Ring, :members, [])

    cond do
      Enum.sort(members) == Enum.sort(expected) ->
        :ok

      attempts == 0 ->
        flunk("#{n} sees #{inspect(members)}, not #{inspect(expected)}")

      true ->
        Process.sleep(20)
        await_members(n, expected, attempts - 1)
    end
  end

  defp await_down(n, attempts \\ 200) do
    cond do
      n not in Node.list() -> :ok
      attempts == 0 -> flunk("#{n} did not stop")
      true -> Process.sleep(20) && await_down(n, attempts - 1)
    end
  end
end
