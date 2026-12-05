defmodule Alternera.Pipelines.StoreSynchronizedNodesDownTest do
  @moduledoc """
  A synchronized pipeline store on three real BEAM nodes, one of which
  stops or loses its store: each test starts two `:peer` nodes of its own
  (`Alternera.Pipelines.StoreRingPeer`), since it leaves one unusable. The
  tests on healthy nodes, which share their peers, are in
  `store_synchronized_nodes_test.exs`.
  """

  # async: false — turns this VM into a distributed node, and sets the
  # application's :features env for the calls the peers make here.
  use ExUnit.Case, async: false

  import Alternera.Pipelines.StoreRingNodes

  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Ring

  @store "shared"

  setup_all do
    start_distribution()
  end

  setup do
    enable_feature()
    nodes = start_nodes(2)
    %{tenant: Ecto.UUID.generate(), nodes: nodes}
  end

  test "a stopped owner fails its keys, or keeps them locally with on_unavailable: :local",
       %{tenant: tenant, nodes: [here, a, b] = nodes} do
    seed(nodes, tenant, :fail)
    other = Ecto.UUID.generate()
    seed(nodes, other, :local)

    key = Enum.find(1..200, &(Ring.owner({tenant, @store, "k#{&1}"}) == b)) |> then(&"k#{&1}")

    local_key =
      Enum.find(1..200, &(Ring.owner({other, @store, "k#{&1}"}) == b)) |> then(&"k#{&1}")

    :peer.stop(Process.get({:peer, b}))
    await_down(b)

    # While `b` is still a member (or just marked unreachable), the call
    # fails at once or keeps the key here; once `:pg` drops `b`, the key
    # has a new owner and starts empty.
    result = at(here, :update, [tenant, ref(), key, inc()])
    assert result == {:error, :store_unavailable} or match?({:ok, 1, _meta}, result)

    assert {:ok, 1, _meta} = at(here, :update, [other, ref(), local_key, inc()])

    Enum.each([here, a], &await_members(&1, [here, a]))
    assert {:ok, _count, _meta} = at(a, :update, [tenant, ref(), key, inc()])
  end

  test "a call that raises on a healthy owner fails, and neither runs here nor marks the owner",
       %{tenant: tenant, nodes: [here, _a, b] = nodes} do
    seed(nodes, tenant, :local)
    key = Enum.find(1..200, &(Ring.owner({tenant, @store, "k#{&1}"}) == b)) |> then(&"k#{&1}")

    # Without its entries table, every store call on `b` raises; `b` itself
    # still answers.
    true = :erpc.call(b, :ets, :delete, [Store.Table.entries()])

    assert {:error, :store_unavailable} = at(here, :update, [tenant, ref(), key, inc()])
    assert Ring.reachable?(b)
    assert :ets.lookup(Store.Table.entries(), {tenant, ref(), key}) == []
  end
end
