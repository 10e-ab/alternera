defmodule AlterneraProxy.Pipelines.StoreTest do
  # Spec 062 (T001): the store's invariants. Every test runs in a tenant of
  # its own (a fresh uuid), so the shared tables need no reset, and passes
  # its limits, so nothing reads the database.
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Pipelines.Store.Table

  setup do
    %{tenant: Ecto.UUID.generate(), limits: Limits.new(%{})}
  end

  defp ref(name \\ "s"), do: {:named, name}

  describe "tenant isolation" do
    test "a key written in one tenant is absent in another", %{tenant: a, limits: limits} do
      b = Ecto.UUID.generate()
      assert :ok = Store.put(a, ref(), "k", "a's value", limits: limits)

      assert {:ok, "a's value", _meta} = Store.get(a, ref(), "k")
      assert :miss = Store.get(b, ref(), "k")
      assert {:ok, false} = Store.delete(b, ref(), "k")
      assert {:ok, "a's value", _meta} = Store.get(a, ref(), "k")
    end

    test "dropping a tenant removes only its rows", %{tenant: a, limits: limits} do
      b = Ecto.UUID.generate()
      :ok = Store.put(a, ref(), "k", 1, limits: limits)
      :ok = Store.put(b, ref(), "k", 2, limits: limits)

      :ok = Store.drop_tenant(a)

      assert :miss = Store.get(a, ref(), "k")
      assert {:ok, 2, _meta} = Store.get(b, ref(), "k")
      assert Store.stats(a, ref()).entries == 0
    end
  end

  describe "values and keys" do
    test "plain data round-trips", %{tenant: t, limits: limits} do
      value = %{"a" => [1, 2.5, "x", nil, true], "b" => %{"c" => false}}
      :ok = Store.put(t, ref(), "k", value, limits: limits)
      assert {:ok, ^value, %{age_s: 0}} = Store.get(t, ref(), "k")
    end

    test "an ordered JSON object keeps its order", %{tenant: t, limits: limits} do
      value = %Jason.OrderedObject{values: [{"z", 1}, {"a", 2}]}
      :ok = Store.put(t, ref(), "k", value, limits: limits)
      assert {:ok, ^value, _meta} = Store.get(t, ref(), "k")
    end

    test "values that are not plain data are refused", %{tenant: t, limits: limits} do
      for value <- [self(), fn -> :ok end, :an_atom, %{an_atom_key: 1}, {1, 2}, make_ref()] do
        assert {:error, :store_invalid_value} = Store.put(t, ref(), "k", value, limits: limits),
               "accepted #{inspect(value)}"
      end

      assert :miss = Store.get(t, ref(), "k")
    end

    test "an empty or non-text key, or a bad store name, is refused", %{tenant: t, limits: l} do
      assert {:error, :store_invalid_value} = Store.put(t, ref(), "", 1, limits: l)
      assert {:error, :store_invalid_value} = Store.put(t, ref(), 42, 1, limits: l)

      assert {:error, :store_invalid_value} =
               Store.put(t, {:named, "has space"}, "k", 1, limits: l)

      assert {:error, :store_invalid_value} = Store.get(t, {:named, ""}, "k")
    end

    test "a key over 1024 bytes is kept under its hash, readable in the listing",
         %{tenant: t, limits: limits} do
      long = String.duplicate("k", 3000)
      :ok = Store.put(t, ref(), long, "v", limits: limits)

      assert {:ok, "v", _meta} = Store.get(t, ref(), long)
      assert [%{key: shown, stored_key: "sha256:" <> _hex}] = Store.list_keys(t, ref()).keys
      assert String.starts_with?(long, shown)
    end
  end

  describe "expiry" do
    test "an entry is absent from the moment it expires", %{tenant: t, limits: limits} do
      :ok = Store.put(t, ref(), "k", "v", ttl_ms: 30, limits: limits)
      assert {:ok, "v", _meta} = Store.get(t, ref(), "k")

      Process.sleep(45)
      assert :miss = Store.get(t, ref(), "k")
    end

    test "ttl 0 never expires", %{tenant: t, limits: limits} do
      :ok = Store.put(t, ref(), "k", "v", ttl: 0, limits: limits)
      assert [%{ttl_s: nil}] = Store.list_keys(t, ref()).keys
    end

    test "without a ttl the store's default applies", %{tenant: t} do
      limits = Limits.new(%{ttl_ms: 30})
      :ok = Store.put(t, ref(), "k", "v", limits: limits)
      Process.sleep(45)
      assert :miss = Store.get(t, ref(), "k")
    end

    test "the sweep removes expired entries and their counts", %{tenant: t, limits: limits} do
      :ok = Store.put(t, ref(), "gone", 1, ttl_ms: 10, limits: limits)
      :ok = Store.put(t, ref(), "kept", 2, limits: limits)
      Process.sleep(20)

      Store.Sweeper.sweep_now()

      assert %{entries: 1} = Store.stats(t, ref())
      assert [%{key: "kept"}] = Store.list_keys(t, ref()).keys
    end
  end

  describe "put" do
    test "if_absent refuses an existing key and keeps its value", %{tenant: t, limits: l} do
      assert :ok = Store.put(t, ref(), "lock", "first", if_absent: true, limits: l)

      assert {:error, :store_key_exists} =
               Store.put(t, ref(), "lock", "second", if_absent: true, limits: l)

      assert {:ok, "first", _meta} = Store.get(t, ref(), "lock")
    end

    test "if_absent writes over an expired entry", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref(), "lock", "old", ttl_ms: 10, limits: l)
      Process.sleep(20)
      assert :ok = Store.put(t, ref(), "lock", "new", if_absent: true, limits: l)
    end

    test "only one of many concurrent if_absent puts wins", %{tenant: t, limits: l} do
      results =
        1..50
        |> Task.async_stream(
          fn n -> Store.put(t, ref(), "lock", n, if_absent: true, limits: l) end,
          max_concurrency: 50
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == :ok)) == 1
      assert Enum.count(results, &(&1 == {:error, :store_key_exists})) == 49
    end

    test "a value over the store's value limit is refused", %{tenant: t} do
      limits = Limits.new(%{max_value_bytes: 100})

      assert {:error, :store_value_too_large} =
               Store.put(t, ref(), "k", String.duplicate("x", 200), limits: limits)
    end
  end

  describe "update" do
    test "replace writes only an existing key", %{tenant: t, limits: l} do
      assert {:error, :store_key_not_found} =
               Store.update(t, ref(), "k", {:replace, 2}, limits: l)

      :ok = Store.put(t, ref(), "k", 1, limits: l)
      assert {:ok, 2, %{created: false}} = Store.update(t, ref(), "k", {:replace, 2}, limits: l)
    end

    test "increment, with create_if_missing and an initial value", %{tenant: t, limits: l} do
      assert {:error, :store_key_not_found} =
               Store.update(t, ref(), "n", {:increment, 1}, limits: l)

      assert {:ok, 11, %{created: true}} =
               Store.update(t, ref(), "n", {:increment, 1},
                 create_if_missing: true,
                 initial: 10,
                 limits: l
               )

      assert {:ok, 8.5, %{created: false}} =
               Store.update(t, ref(), "n", {:increment, -2.5}, limits: l)
    end

    test "50 concurrent increments add up exactly", %{tenant: t, limits: l} do
      1..50
      |> Task.async_stream(
        fn _n ->
          Store.update(t, ref(), "hits", {:increment, 1}, create_if_missing: true, limits: l)
        end,
        max_concurrency: 50
      )
      |> Stream.run()

      assert {:ok, 50, _meta} = Store.get(t, ref(), "hits")
    end

    test "merge adds to a stored map", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref(), "m", %{"a" => 1}, limits: l)

      assert {:ok, %{"a" => 1, "b" => 2}, _} =
               Store.update(t, ref(), "m", {:merge, %{"b" => 2}}, limits: l)

      assert {:ok, %{"x" => 1}, %{created: true}} =
               Store.update(t, ref(), "new", {:merge, %{"x" => 1}},
                 create_if_missing: true,
                 limits: l
               )
    end

    test "concurrent merges of different fields all land", %{tenant: t, limits: l} do
      1..30
      |> Task.async_stream(
        fn n ->
          Store.update(t, ref(), "m", {:merge, %{"f#{n}" => n}},
            create_if_missing: true,
            limits: l
          )
        end,
        max_concurrency: 30
      )
      |> Stream.run()

      assert {:ok, map, _meta} = Store.get(t, ref(), "m")
      assert map_size(map) == 30
    end

    test "an increment that overflows is refused and the writer keeps serving", %{
      tenant: t,
      limits: l
    } do
      :ok = Store.put(t, ref(), "f", 1.0e308, limits: l)

      assert {:error, :store_value_too_large} =
               Store.update(t, ref(), "f", {:increment, 1.0e308}, limits: l)

      assert {:ok, 1.0e308, _} = Store.get(t, ref(), "f")

      assert {:ok, 2, _} =
               Store.update(t, ref(), "n", {:increment, 2}, create_if_missing: true, limits: l)
    end

    test "a type mismatch leaves the value unchanged", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref(), "s", "text", limits: l)
      :ok = Store.put(t, ref(), "l", [1], limits: l)

      assert {:error, :store_type_mismatch} =
               Store.update(t, ref(), "s", {:increment, 1}, limits: l)

      assert {:error, :store_type_mismatch} =
               Store.update(t, ref(), "l", {:merge, %{"a" => 1}}, limits: l)

      assert {:error, :store_type_mismatch} =
               Store.update(t, ref(), "l", {:increment, "x"}, limits: l)

      assert {:ok, "text", _} = Store.get(t, ref(), "s")
      assert {:ok, [1], _} = Store.get(t, ref(), "l")
    end

    test "an update keeps the expiry unless it sets a ttl", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref(), "n", 1, ttl_ms: 40, limits: l)
      {:ok, 2, _} = Store.update(t, ref(), "n", {:increment, 1}, limits: l)
      Process.sleep(55)
      assert :miss = Store.get(t, ref(), "n")
    end
  end

  describe "delete and clear" do
    test "delete reports whether the key was there", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref(), "k", 1, limits: l)
      assert {:ok, true} = Store.delete(t, ref(), "k")
      assert {:ok, false} = Store.delete(t, ref(), "k")
    end

    test "clear empties one store and leaves the others", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref("a"), "k1", 1, limits: l)
      :ok = Store.put(t, ref("a"), "k2", 1, limits: l)
      :ok = Store.put(t, ref("b"), "k", 1, limits: l)

      assert {:ok, 2} = Store.clear(t, ref("a"))
      assert %{entries: 0, bytes: 0} = Store.stats(t, ref("a"))
      assert {:ok, 1, _} = Store.get(t, ref("b"), "k")
    end
  end

  describe "dropping rows another node owns" do
    # `Store.drop_unowned/2` scans, then asks the writer to drop: a row
    # written between the two keeps its new value.
    test "the writer drops a row only while its seq is the one scanned",
         %{tenant: tenant, limits: limits} do
      key = {tenant, ref(), "k"}
      :ok = Store.put(tenant, ref(), "k", 1, limits: limits)

      [{^key, _entry, _read, scanned, _expires, _indexed}] =
        :ets.lookup(Store.Table.entries(), key)

      :ok = Store.put(tenant, ref(), "k", 2, limits: limits)
      assert {:ok, 0} = Store.call(tenant, {:drop_keys, [{key, scanned}]})
      assert {:ok, 2, _meta} = Store.get(tenant, ref(), "k")

      [{^key, _entry, _read, now, _expires, _indexed}] = :ets.lookup(Store.Table.entries(), key)
      assert {:ok, 1} = Store.call(tenant, {:drop_keys, [{key, now}]})
      assert :miss = Store.get(tenant, ref(), "k")
    end
  end

  describe "accounting" do
    test "the counters equal a scan after a mixed run", %{tenant: t, limits: l} do
      :rand.seed(:exsss, {1, 2, 3})

      for _round <- 1..400 do
        key = "k#{:rand.uniform(40)}"
        store = ref(Enum.random(["a", "b"]))

        case :rand.uniform(5) do
          1 ->
            Store.delete(t, store, key)

          2 ->
            Store.update(t, store, key, {:increment, 1}, create_if_missing: true, limits: l)

          3 ->
            Store.put(t, store, key, String.duplicate("x", :rand.uniform(300)),
              if_absent: true,
              limits: l
            )

          _ ->
            Store.put(t, store, key, %{"n" => :rand.uniform(1000)}, limits: l)
        end
      end

      for store <- [ref("a"), ref("b")] do
        keys = Store.list_keys(t, store, limit: 1000).keys
        stats = Store.stats(t, store)
        assert stats.entries == length(keys)
        assert stats.bytes == Enum.sum(Enum.map(keys, & &1.bytes))
      end

      tenant = Store.tenant_stats(t)
      assert tenant.entries == Store.stats(t, ref("a")).entries + Store.stats(t, ref("b")).entries
      assert tenant.bytes == Store.stats(t, ref("a")).bytes + Store.stats(t, ref("b")).bytes
    end

    test "reads count hits and misses", %{tenant: t, limits: l} do
      :ok = Store.put(t, ref(), "k", 1, limits: l)
      Store.get(t, ref(), "k")
      Store.get(t, ref(), "k")
      Store.get(t, ref(), "nope")
      assert %{hits: 2, misses: 1} = Store.stats(t, ref())
    end

    test "reads counted on every scheduler add up, and a store only read is listed",
         %{tenant: t} do
      # Readers at once land on several schedulers, each bumping its own row.
      readers = 4 * :erlang.system_info(:schedulers)

      1..readers
      |> Enum.map(fn _ -> Task.async(fn -> Store.get(t, ref("read-only"), "k") end) end)
      |> Task.await_many()

      assert %{misses: ^readers, hits: 0, entries: 0} = Store.stats(t, ref("read-only"))
      assert [%{ref: {:named, "read-only"}}] = Store.list_stores(t)

      :miss = Store.get(t, ref("dropped"), "k")
      :ok = Store.drop_store(t, ref("dropped"))
      assert %{misses: 0} = Store.stats(t, ref("dropped"))
      assert :ets.match_object(Table.reads(), {{{t, ref("dropped")}, :_}, :_, :_, :_}) == []
      assert [%{ref: {:named, "read-only"}}] = Store.list_stores(t)

      :ok = Store.drop_tenant(t)
      assert %{misses: 0} = Store.stats(t, ref("read-only"))
      assert :ets.match_object(Table.reads(), {{{t, :_}, :_}, :_, :_, :_}) == []
    end
  end

  describe "body files" do
    @tag :tmp_dir
    test "a body file lives exactly as long as its entry", %{tenant: t, limits: l, tmp_dir: dir} do
      path = Path.join(dir, "body")
      File.write!(path, "hello")
      value = %{"status" => 200, "body" => {:file, path, 5}}

      :ok = Store.put(t, ref(), "r", value, kind: :response, limits: l)
      assert File.exists?(path)
      assert Store.stats(t, ref()).disk_bytes == 5

      # Replacing the entry releases the old file.
      path2 = Path.join(dir, "body2")
      File.write!(path2, "hi")

      :ok =
        Store.put(t, ref(), "r", %{value | "body" => {:file, path2, 2}},
          kind: :response,
          limits: l
        )

      refute File.exists?(path)

      {:ok, true} = Store.delete(t, ref(), "r")
      refute File.exists?(path2)
      assert Store.stats(t, ref()).disk_bytes == 0
    end
  end

  describe "entries" do
    test "lists live entries oldest first, by prefix, up to a limit", %{tenant: t, limits: l} do
      for k <- ["user:1", "user:2", "order:1", "user:3"],
          do: :ok = Store.put(t, ref(), k, k, limits: l)

      :ok = Store.put(t, ref(), "user:old", "x", ttl_ms: 10, limits: l)
      Process.sleep(20)

      assert {:ok, all, %{truncated: false}} = Store.entries(t, ref())
      assert Enum.map(all, & &1.key) == ["user:1", "user:2", "order:1", "user:3"]

      assert {:ok, users, %{truncated: false}} = Store.entries(t, ref(), prefix: "user:")
      assert Enum.map(users, & &1.value) == ["user:1", "user:2", "user:3"]

      assert {:ok, [first, second], %{truncated: true}} =
               Store.entries(t, ref(), prefix: "user:", limit: 2)

      assert {first.key, second.key} == {"user:1", "user:2"}
      assert %{age_s: 0} = first
    end

    test "another tenant's entries are never listed", %{tenant: t, limits: l} do
      :ok = Store.put(Ecto.UUID.generate(), ref(), "k", 1, limits: l)
      assert {:ok, [], %{truncated: false}} = Store.entries(t, ref())
    end
  end
end
