defmodule Alternera.Pipelines.StoreSynchronizedNodesTest do
  @moduledoc """
  A synchronized pipeline store on three real BEAM nodes: this one and two
  `:peer` nodes running the store and nothing else of the application
  (`Alternera.Pipelines.StoreRingPeer`). Each key has one owner among the three,
  so the tests use many keys to land on every owner.

  The peers are started once for the module and every test writes under a
  tenant of its own. The tests that stop a peer or break its store are in
  `store_synchronized_nodes_down_test.exs`, with fresh peers each.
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
    enable_feature()
    %{nodes: start_nodes(2)}
  end

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  test "increments from every node add up to one count", %{tenant: tenant, nodes: nodes} do
    seed(nodes, tenant, :fail)

    nodes
    |> Enum.flat_map(fn n ->
      for _ <- 1..30, do: Task.async(fn -> at(n, :update, [tenant, ref(), "count", inc()]) end)
    end)
    |> Task.await_many(10_000)
    |> Enum.each(&assert {:ok, _value, _meta} = &1)

    for n <- nodes, do: assert({:ok, 90, _meta} = at(n, :get, [tenant, ref(), "count"]))
  end

  test "every node sees one value per key, and if_absent refuses a second writer",
       %{tenant: tenant, nodes: [here, a, b] = nodes} do
    seed(nodes, tenant, :fail)
    keys = for i <- 1..30, do: "event-#{i}"

    for key <- keys, do: assert(:ok = at(a, :put, [tenant, ref(), key, key, put_opts()]))

    for key <- keys do
      assert {:error, :store_key_exists} =
               at(b, :put, [tenant, ref(), key, "again", put_opts(if_absent: true)])

      assert {:ok, ^key, _meta} = at(here, :get, [tenant, ref(), key])
    end

    owners = keys |> Enum.map(&Ring.owner({tenant, @store, &1})) |> Enum.uniq() |> Enum.sort()
    assert owners == Enum.sort(nodes), "the keys should land on every node"

    assert {:ok, true} = at(b, :delete, [tenant, ref(), "event-1"])
    for n <- nodes, do: assert(:miss = at(n, :get, [tenant, ref(), "event-1"]))
  end

  test "entries, stats, list_keys and clear cover every node",
       %{tenant: tenant, nodes: [here, a, _b] = nodes} do
    seed(nodes, tenant, :fail)
    for i <- 1..24, do: :ok = at(a, :put, [tenant, ref(), "k#{i}", i, put_opts()])

    assert {:ok, listed, %{truncated: false}} = Store.entries(tenant, ref(), limit: 100)
    assert length(listed) == 24
    assert {:ok, ten, %{truncated: true}} = Store.entries(tenant, ref(), limit: 10)
    assert length(ten) == 10

    assert %{entries: 24} = Store.stats(tenant, ref())

    pages = list_all(tenant, nil, [])
    assert pages |> Enum.map(& &1.key) |> Enum.sort() == Enum.sort(for i <- 1..24, do: "k#{i}")

    assert {:ok, 24} = at(here, :clear, [tenant, ref()])
    assert %{entries: 0} = Store.stats(tenant, ref())
  end

  test "a cache container's entry kept on another node lists as plain data",
       %{tenant: tenant, nodes: [_here, a, _b] = nodes} do
    seed(nodes, tenant, :fail)
    key = "$cache/c/k"

    :ok =
      :erpc.call(a, Alternera.CacheEntryFixtures, :put_container_entry!, [
        tenant,
        @store,
        key
      ])

    :ok = at(a, :put, [tenant, ref(), "k1", 1, put_opts()])

    assert {:ok, listed, %{truncated: false}} = Store.entries(tenant, ref(), limit: 100)
    assert %{value: value} = Enum.find(listed, &(&1.key == key))
    assert ["set", %Jason.OrderedObject{}] = value["phases"]["request"]["last_value"]
    assert Store.plain(value) == :ok
    refute Enum.any?(listed, &Map.has_key?(&1, :kind))
  end

  test "a value holding a body file is refused, since its owner may be another node",
       %{tenant: tenant, nodes: nodes} do
    seed(nodes, tenant, :fail)
    value = %{"status" => 200, "body" => {:file, "/nonexistent/body", 3}}

    assert {:error, :store_invalid_value} = Store.put(tenant, ref(), "r", value, put_opts())

    assert {:error, :store_invalid_value} =
             Store.update(tenant, ref(), "r", {:replace, value}, limits: limits())

    assert {:error, :store_invalid_value} =
             Store.update(tenant, ref(), "r", {:increment, 1},
               limits: limits(),
               create_if_missing: true,
               initial: value
             )

    assert :ok = Store.put(tenant, ref(), "r", %{"status" => 200}, put_opts())
  end

  test "merged pages take a prefix of each node's page, so the cursor skips no row" do
    row = fn seq, age -> %{seq: seq, age_s: age, key: "s#{seq}"} end

    # Node a's rows in `seq` order are not in age order (a read re-indexes
    # a row under a new `seq`): the oldest comes last.
    pages = [
      {:a@host, %{keys: [row.(1, 5), row.(2, 1), row.(3, 9)], next: nil}},
      {:b@host, %{keys: [row.(7, 4)], next: nil}}
    ]

    page = Store.merge_pages(pages, %{}, 2)
    assert Enum.map(page.keys, & &1.key) == ["s1", "s7"]
    assert page.next == "a@host=1,b@host=7"

    # Paging on through every row lists each one once: with the cursor
    # taken from the oldest row, `a=3`, rows 1 and 2 were never listed.
    listed = page_through(pages, %{}, [])
    assert Enum.sort(listed) == ["s1", "s2", "s3", "s7"]
  end

  defp page_through(pages, cursor, acc) do
    left =
      for {node, p} <- pages,
          do: {node, %{p | keys: Enum.filter(p.keys, &(&1.seq > Map.get(cursor, node, 0)))}}

    page = Store.merge_pages(left, cursor, 2)
    acc = acc ++ Enum.map(page.keys, & &1.key)

    case page.next do
      nil ->
        acc

      next ->
        cursor =
          for part <- String.split(next, ","), into: %{} do
            [n, seq] = String.split(part, "=")
            {String.to_existing_atom(n), String.to_integer(seq)}
          end

        page_through(pages, cursor, acc)
    end
  end

  defp list_all(tenant, cursor, acc) do
    page = Store.list_keys(tenant, ref(), limit: 5, after: cursor)
    acc = acc ++ page.keys
    if page.next, do: list_all(tenant, page.next, acc), else: acc
  end
end
