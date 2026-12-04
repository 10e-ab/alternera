defmodule Alternera.Pipelines.StoreSynchronizedNodesTest do
  @moduledoc """
  A synchronized pipeline store on three real BEAM nodes: this one and two
  `:peer` nodes running the store and nothing else of the application
  (`Alternera.Pipelines.StoreRingPeer`). Each key has one owner among the three,
  so the tests use many keys to land on every owner.
  """

  # async: false — turns this VM into a distributed node, and sets the
  # application's :features env for the calls the peers make here.
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Pipelines.StoreRingPeer

  @store "shared"
  @limits Limits.new(%{})

  setup_all do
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

  setup do
    features = Application.get_env(:alternera, :features)
    Application.put_env(:alternera, :features, %{synchronized_store: true})

    on_exit(fn ->
      if features,
        do: Application.put_env(:alternera, :features, features),
        else: Application.delete_env(:alternera, :features)
    end)

    [a, b] = start_peers(2)
    nodes = [node(), a, b]
    Enum.each(nodes, &await_members(&1, nodes))
    %{tenant: Ecto.UUID.generate(), nodes: nodes, a: a, b: b}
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

  test "a value holding a body file is refused, since its owner may be another node",
       %{tenant: tenant, nodes: nodes} do
    seed(nodes, tenant, :fail)
    value = %{"status" => 200, "body" => {:file, "/nonexistent/body", 3}}

    assert {:error, :store_invalid_value} = Store.put(tenant, ref(), "r", value, put_opts())

    assert {:error, :store_invalid_value} =
             Store.update(tenant, ref(), "r", {:replace, value}, limits: @limits)

    assert {:error, :store_invalid_value} =
             Store.update(tenant, ref(), "r", {:increment, 1},
               limits: @limits,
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

  # -- helpers ----------------------------------------------------------------

  defp ref, do: {:named, @store}
  defp inc, do: {:increment, 1}

  defp put_opts(extra \\ []), do: [limits: @limits] ++ extra

  # `Store` called on node `n`; `update` with resolved limits, as a
  # synchronized write carries them.
  defp at(n, :update, [tenant, ref, key, mode]),
    do: at(n, :update, [tenant, ref, key, mode, [limits: @limits, create_if_missing: true]])

  defp at(n, fun, args) when n == node(), do: apply(Store, fun, args)
  defp at(n, fun, args), do: :erpc.call(n, Store, fun, args)

  defp seed(nodes, tenant, on_unavailable) do
    for n <- nodes do
      if n == node(),
        do: StoreRingPeer.seed_mode(tenant, @store, on_unavailable),
        else: :ok = :erpc.call(n, StoreRingPeer, :seed_mode, [tenant, @store, on_unavailable])
    end
  end

  defp list_all(tenant, cursor, acc) do
    page = Store.list_keys(tenant, ref(), limit: 5, after: cursor)
    acc = acc ++ page.keys
    if page.next, do: list_all(tenant, page.next, acc), else: acc
  end

  # The peers start and boot at once, each in a task (a quarter of a second
  # apiece one after the other). A task starts its peer unlinked, since a
  # peer linked to the task would stop when the task ends; the test process
  # links to it instead, as `:peer.start_link/1` would have.
  defp start_peers(count) do
    test_node = node()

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
