defmodule Alternera.Pipelines.StoreRingNodes do
  @moduledoc """
  The three-node setup of the synchronized store's tests: this VM made a
  distributed node, `:peer` nodes booted with `StoreRingPeer`, and the
  helpers that call `Store` on any of them.

  `store_synchronized_nodes_test.exs` starts its peers once for the module;
  `store_synchronized_nodes_down_test.exs`, whose tests stop a peer or break
  its store, starts fresh ones for each test.
  """

  import ExUnit.Assertions, only: [flunk: 1]
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Pipelines.StoreRingPeer

  @store "shared"

  @doc "The named store every test uses."
  def store, do: @store

  @doc "The resolved limits a synchronized write carries."
  def limits, do: Limits.new(%{})

  @doc """
  Makes this VM a distributed node unless it is one; it stops being one
  when the calling test module (or test) ends. Call it from `setup_all`.
  """
  def start_distribution do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      # Long names on loopback: a short name needs the machine's hostname to
      # resolve, which CI and a laptop do not promise.
      name = :"store_ring_test_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  @doc """
  Turns the synchronized store feature on in the application env, for the
  calls the peers make here, until the calling test (or module) ends.
  """
  def enable_feature do
    features = Application.get_env(:alternera, :features)
    Application.put_env(:alternera, :features, %{synchronized_store: true})

    on_exit(fn ->
      if features,
        do: Application.put_env(:alternera, :features, features),
        else: Application.delete_env(:alternera, :features)
    end)
  end

  @doc """
  Starts `count` peers, waits until all three nodes see the same ring and
  returns `[node() | peers]`. The peers stop when the caller's test (or
  module, from `setup_all`) ends; each peer's controlling process is kept
  in the caller's dictionary under `{:peer, node}`.

  The peers start and boot at once, each in a task (a quarter of a second
  apiece one after the other). A task starts its peer unlinked, since a
  peer linked to the task would stop when the task ends; the caller links
  to it instead, as `:peer.start_link/1` would have.
  """
  def start_nodes(count) do
    test_node = node()

    peers =
      1..count
      |> Enum.map(fn _ ->
        Task.async(fn ->
          {:ok, peer, node} =
            :peer.start(%{
              name: :peer.random_name(),
              host: ~c"127.0.0.1",
              longnames: true,
              connection: :standard_io,
              args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
            })

          Node.connect(node)
          :ok = :erpc.call(node, StoreRingPeer, :boot, [test_node])
          {peer, node}
        end)
      end)
      |> Task.await_many(30_000)
      |> Enum.map(fn {peer, node} ->
        Process.link(peer)

        on_exit(fn ->
          try do
            :peer.stop(peer)
          catch
            :exit, _ -> :ok
          end
        end)

        Process.put({:peer, node}, peer)
        node
      end)

    nodes = [node() | peers]
    Enum.each(nodes, &await_members(&1, nodes))
    nodes
  end

  def ref, do: {:named, @store}
  def inc, do: {:increment, 1}

  def put_opts(extra \\ []), do: [limits: limits()] ++ extra

  @doc """
  `Store` called on node `n`; `update` with resolved limits, as a
  synchronized write carries them.
  """
  def at(n, :update, [tenant, ref, key, mode]),
    do: at(n, :update, [tenant, ref, key, mode, [limits: limits(), create_if_missing: true]])

  def at(n, fun, args) when n == node(), do: apply(Store, fun, args)
  def at(n, fun, args), do: :erpc.call(n, Store, fun, args)

  @doc "Makes the store synchronized for `tenant` on every node."
  def seed(nodes, tenant, on_unavailable) do
    for n <- nodes do
      if n == node(),
        do: StoreRingPeer.seed_mode(tenant, @store, on_unavailable),
        else: :ok = :erpc.call(n, StoreRingPeer, :seed_mode, [tenant, @store, on_unavailable])
    end
  end

  def await_members(n, expected, attempts \\ 200) do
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

  def await_down(n, attempts \\ 200) do
    cond do
      n not in Node.list() -> :ok
      attempts == 0 -> flunk("#{n} did not stop")
      true -> Process.sleep(20) && await_down(n, attempts - 1)
    end
  end
end
