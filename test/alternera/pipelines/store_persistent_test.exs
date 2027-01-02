defmodule Alternera.Pipelines.StorePersistentTest do
  @moduledoc """
  A persistent pipeline store (`Store.Persistent`) through `Pipelines.Store`:
  the operations in the database, expiry, the limits and `when_full`, the
  read cache, and what stays in memory. Concurrent updates on real
  connections are in `StorePersistentConcurrencyTest`.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Licensing
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Pipelines.Store.ReadCache
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Repo
  alias Alternera.StepWait
  alias Alternera.TestHelpers

  @ref {:named, "kept"}

  setup do
    features = Application.get_env(:alternera, :features, %{})
    Licensing.put_test_override(:features, Map.put(features, :persistent_store, true))
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant.id, features: features}
  end

  defp persistent(tenant, attrs \\ %{}) do
    {:ok, config} =
      StoreConfig.create(
        Map.merge(
          %{
            tenant_id: tenant,
            name: "kept",
            kind: :persistent,
            reads: :database,
            read_cache_ms: 0
          },
          attrs
        ),
        authorize?: false,
        tenant: tenant
      )

    config
  end

  defp limits(overrides \\ %{}), do: Limits.new(overrides)

  defp rows(tenant) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM pipeline_store_entries WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant)
      ])

    count
  end

  describe "operations" do
    test "values round-trip exactly, in the database", %{tenant: tenant} do
      persistent(tenant)

      values = [
        "text",
        <<255, 0, 1>>,
        42,
        1.5,
        true,
        nil,
        [1, "two", %{"three" => 3}],
        %{"nested" => %{"list" => [1.0, false]}},
        Jason.OrderedObject.new([{"b", 1}, {"a", 2}])
      ]

      for {value, i} <- Enum.with_index(values) do
        assert :ok = Store.put(tenant, @ref, "k#{i}", value, limits: limits())
        assert {:ok, ^value, %{age_s: 0}} = Store.get(tenant, @ref, "k#{i}")
      end

      assert rows(tenant) == length(values)
      assert %{entries: 9} = Store.stats(tenant, @ref)
    end

    test "a step in a connection's process gets the same answers, until its time is up",
         %{tenant: tenant} do
      persistent(tenant)
      opts = [limits: limits(), create_if_missing: true]

      StepWait.within(5_000, fn ->
        assert :ok = Store.put(tenant, @ref, "k", %{"a" => 1}, limits: limits())
        assert {:ok, %{"a" => 1}, _meta} = Store.get(tenant, @ref, "k")
        assert {:ok, 1, %{created: true}} = Store.update(tenant, @ref, "n", {:increment, 1}, opts)
        assert {:ok, true} = Store.delete(tenant, @ref, "k")
        assert :miss = Store.get(tenant, @ref, "k")
        assert :ok = Store.put(tenant, {:named, "local"}, "k", 1, limits: limits())
      end)

      assert Process.info(self(), :monitors) == {:monitors, []}
      refute_receive _late, 20

      # Nothing has time to answer; what is in memory needs none.
      StepWait.within(0, fn ->
        assert_raise StepWait.TimeoutError, fn -> Store.get(tenant, @ref, "n") end
        assert {:ok, 1, _meta} = Store.get(tenant, {:named, "local"}, "k")
      end)
    end

    test "put if_absent refuses a live key and replaces an expired one", %{tenant: tenant} do
      persistent(tenant)

      assert :ok = Store.put(tenant, @ref, "once", 1, limits: limits(), if_absent: true)

      assert {:error, :store_key_exists} =
               Store.put(tenant, @ref, "once", 2, limits: limits(), if_absent: true)

      # Written two seconds old with a one-second lifetime: expired.
      :ok = Store.put(tenant, @ref, "gone", 1, limits: limits(), ttl_ms: 1_000, age_ms: 2_000)
      assert :miss = Store.get(tenant, @ref, "gone")
      assert :ok = Store.put(tenant, @ref, "gone", 2, limits: limits(), if_absent: true)
      assert {:ok, 2, _meta} = Store.get(tenant, @ref, "gone")
    end

    test "update increments, merges, refuses a wrong type and keeps the expiry",
         %{tenant: tenant} do
      persistent(tenant)
      opts = [limits: limits(), create_if_missing: true]

      assert {:ok, 1, %{created: true}} = Store.update(tenant, @ref, "n", {:increment, 1}, opts)
      assert {:ok, 3, %{created: false}} = Store.update(tenant, @ref, "n", {:increment, 2}, opts)

      assert {:error, :store_type_mismatch} =
               Store.update(tenant, @ref, "n", {:merge, %{"a" => 1}}, opts)

      assert {:error, :store_key_not_found} =
               Store.update(tenant, @ref, "none", {:replace, 1}, limits: limits())

      assert {:ok, %{"a" => 1, "b" => 2}, _meta} =
               Store.update(tenant, @ref, "m", {:merge, %{"a" => 1, "b" => 2}}, opts)

      :ok = Store.put(tenant, @ref, "ttl", 0, limits: limits(), ttl_ms: 60_000)
      {:ok, 60_000} = Store.lifetime_ms(tenant, @ref, "ttl")
      {:ok, 1, _meta} = Store.update(tenant, @ref, "ttl", {:increment, 1}, opts)
      assert {:ok, 60_000} = Store.lifetime_ms(tenant, @ref, "ttl")

      :ok = Store.put(tenant, @ref, "forever", 0, limits: limits(), ttl_ms: 0)
      assert {:ok, nil} = Store.lifetime_ms(tenant, @ref, "forever")
    end

    test "an increment of an expired key starts again", %{tenant: tenant} do
      persistent(tenant)
      :ok = Store.put(tenant, @ref, "n", 10, limits: limits(), ttl_ms: 1_000, age_ms: 2_000)

      assert {:ok, 1, %{created: true}} =
               Store.update(tenant, @ref, "n", {:increment, 1},
                 limits: limits(),
                 create_if_missing: true
               )
    end

    test "delete, clear, entries and list_keys", %{tenant: tenant} do
      persistent(tenant)
      for i <- 1..5, do: :ok = Store.put(tenant, @ref, "key-#{i}", i, limits: limits())
      :ok = Store.put(tenant, @ref, "other", 0, limits: limits())

      assert {:ok, true} = Store.delete(tenant, @ref, "key-5")
      assert {:ok, false} = Store.delete(tenant, @ref, "key-5")

      assert {:ok, listed, %{truncated: false}} = Store.entries(tenant, @ref, prefix: "key-")
      assert Enum.map(listed, & &1.key) == ["key-1", "key-2", "key-3", "key-4"]
      assert {:ok, [_one, _two], %{truncated: true}} = Store.entries(tenant, @ref, limit: 2)

      first = Store.list_keys(tenant, @ref, limit: 3)
      assert Enum.map(first.keys, & &1.key) == ["key-1", "key-2", "key-3"]
      assert %{kind: :value, ttl_s: ttl} = hd(first.keys)
      assert is_integer(ttl)
      second = Store.list_keys(tenant, @ref, limit: 3, after: first.next)
      assert Enum.map(second.keys, & &1.key) == ["key-4", "other"]
      assert second.next == nil

      assert {:ok, 1} = Store.delete_prefix(tenant, @ref, "oth")
      assert {:ok, 4} = Store.clear(tenant, @ref)
      assert rows(tenant) == 0
    end

    test "a long key is stored by its hash and listed by its readable start",
         %{tenant: tenant} do
      persistent(tenant)
      long = String.duplicate("x", 2_000)

      :ok = Store.put(tenant, @ref, long, 1, limits: limits())
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, long)

      assert %{keys: [%{stored_key: "sha256:" <> _hex, key: readable}]} =
               Store.list_keys(tenant, @ref)

      assert readable == long
    end

    test "a body file is refused; a value over the store's cap too", %{tenant: tenant} do
      persistent(tenant)

      assert {:error, :store_invalid_value} =
               Store.put(tenant, @ref, "f", %{"body" => {:file, "/tmp/x", 3}}, limits: limits())

      assert {:error, :store_value_too_large} =
               Store.put(tenant, @ref, "big", String.duplicate("a", 200),
                 limits: limits(%{max_value_bytes: 100})
               )

      assert rows(tenant) == 0
    end

    test "expired rows are skipped by reads and deleted by the sweep", %{tenant: tenant} do
      persistent(tenant)
      :ok = Store.put(tenant, @ref, "old", 1, limits: limits(), ttl_ms: 1_000, age_ms: 2_000)
      :ok = Store.put(tenant, @ref, "new", 1, limits: limits())

      assert :miss = Store.get(tenant, @ref, "old")
      assert %{keys: [%{key: "new"}]} = Store.list_keys(tenant, @ref)
      assert %{entries: 1} = Store.stats(tenant, @ref)
      assert rows(tenant) == 2

      assert {:ok, removed} = Persistent.sweep_expired()
      assert removed >= 1
      assert rows(tenant) == 1
    end

    test "the rows go with their tenant", %{tenant: tenant} do
      persistent(tenant)
      :ok = Store.put(tenant, @ref, "k", 1, limits: limits())
      Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant)])
      assert rows(tenant) == 0
    end
  end

  describe "when full" do
    test "refuse answers store_full for a new key and still writes one that is there",
         %{tenant: tenant} do
      persistent(tenant, %{max_entries: 2})

      :ok = Store.put(tenant, @ref, "a", 1, limits: Limits.resolve(tenant, @ref))
      :ok = Store.put(tenant, @ref, "b", 1, limits: Limits.resolve(tenant, @ref))

      assert {:error, :store_full} =
               Store.put(tenant, @ref, "c", 1, limits: Limits.resolve(tenant, @ref))

      assert {:error, :store_full} =
               Store.update(tenant, @ref, "c", {:increment, 1},
                 limits: Limits.resolve(tenant, @ref),
                 create_if_missing: true
               )

      assert :ok = Store.put(tenant, @ref, "a", 2, limits: Limits.resolve(tenant, @ref))

      assert {:ok, 2, _meta} =
               Store.update(tenant, @ref, "b", {:increment, 1},
                 limits: Limits.resolve(tenant, @ref)
               )

      assert rows(tenant) == 2
    end

    test "evict removes the entries that expire soonest first", %{tenant: tenant} do
      persistent(tenant, %{max_entries: 3, when_full: :evict})
      limits = fn -> Limits.resolve(tenant, @ref) end

      :ok = Store.put(tenant, @ref, "forever", 1, limits: limits.(), ttl_ms: 0)
      :ok = Store.put(tenant, @ref, "soon", 1, limits: limits.(), ttl_ms: 10_000)
      :ok = Store.put(tenant, @ref, "later", 1, limits: limits.(), ttl_ms: 60_000)

      assert :ok = Store.put(tenant, @ref, "new", 1, limits: limits.())
      assert :miss = Store.get(tenant, @ref, "soon")
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "new")
      assert %{evictions: evictions} = Store.stats(tenant, @ref)
      assert evictions >= 1
    end

    test "evict replaces a key that is there without evicting another", %{tenant: tenant} do
      persistent(tenant, %{max_entries: 2, when_full: :evict})
      limits = fn -> Limits.resolve(tenant, @ref) end

      :ok = Store.put(tenant, @ref, "a", 1, limits: limits.())
      :ok = Store.put(tenant, @ref, "b", 1, limits: limits.())

      assert :ok = Store.put(tenant, @ref, "a", 2, limits: limits.())

      assert {:error, :store_key_exists} =
               Store.put(tenant, @ref, "b", 3, limits: limits.(), if_absent: true)

      assert {:ok, 2, _meta} = Store.get(tenant, @ref, "a")
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "b")
      assert %{evictions: 0} = Store.stats(tenant, @ref)
    end
  end

  describe "read cache" do
    test "a read is answered from this node's copy for read_cache_ms; a write drops it",
         %{tenant: tenant} do
      persistent(tenant, %{read_cache_ms: 60_000})
      :ok = Store.put(tenant, @ref, "k", 1, limits: limits())
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "k")

      # Changed behind the store's back: the copy still answers.
      Repo.query!(
        "UPDATE pipeline_store_entries SET value = $1 WHERE tenant_id = $2",
        [:erlang.term_to_binary(2), Ecto.UUID.dump!(tenant)]
      )

      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "k")
      ReadCache.drop({tenant, "kept", "k"})
      assert {:ok, 2, _meta} = Store.get(tenant, @ref, "k")

      # A write through the store drops the copy at once.
      :ok = Store.put(tenant, @ref, "k", 3, limits: limits())
      assert {:ok, 3, _meta} = Store.get(tenant, @ref, "k")
    end

    test "a cached entry is not served past its expiry, nor kept by a read a drop overtook",
         %{tenant: tenant} do
      now = System.os_time(:millisecond)
      found = %{value: 1, bytes: 10, written_ms: now - 10, expires_ms: now - 1}

      gone = {tenant, "kept", "gone"}
      :ok = ReadCache.put(gone, found, 60_000, ReadCache.token(gone))
      assert ReadCache.get(gone) == :miss

      # A read took its token, then a write to the store dropped a key
      # before the read's answer arrived: that answer may be the old value.
      raced = {tenant, "kept", "raced"}
      token = ReadCache.token(raced)
      ReadCache.drop({tenant, "kept", "other"})
      live = %{found | expires_ms: nil}
      :ok = ReadCache.put(raced, live, 60_000, token)
      assert ReadCache.get(raced) == :miss

      :ok = ReadCache.put(raced, live, 60_000, ReadCache.token(raced))
      assert {:hit, ^live} = ReadCache.get(raced)
    end

    test "a missing key is remembered as absent", %{tenant: tenant} do
      persistent(tenant, %{read_cache_ms: 60_000})
      assert :miss = Store.get(tenant, @ref, "later")

      Repo.query!(
        "INSERT INTO pipeline_store_entries " <>
          "(tenant_id, store, key, readable_key, value, value_bytes, written_at) " <>
          "VALUES ($1, 'kept', 'later', 'later', $2, 10, now())",
        [Ecto.UUID.dump!(tenant), :erlang.term_to_binary(1)]
      )

      assert :miss = Store.get(tenant, @ref, "later")
      ReadCache.drop({tenant, "kept", "later"})
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "later")
    end

    test "read_cache_ms 0 asks the database every time", %{tenant: tenant} do
      persistent(tenant)
      :ok = Store.put(tenant, @ref, "k", 1, limits: limits())
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "k")

      Repo.query!("UPDATE pipeline_store_entries SET value = $1 WHERE tenant_id = $2", [
        :erlang.term_to_binary(2),
        Ecto.UUID.dump!(tenant)
      ])

      assert {:ok, 2, _meta} = Store.get(tenant, @ref, "k")
    end
  end

  describe "mode" do
    test "$cache/ keys stay in memory", %{tenant: tenant} do
      persistent(tenant)
      :ok = Store.put(tenant, @ref, "$cache/x", 1, limits: limits())
      assert {:ok, 1, _meta} = Store.get(tenant, @ref, "$cache/x")
      assert rows(tenant) == 0
    end

    test "without the licence the store is local", %{tenant: tenant, features: features} do
      persistent(tenant)
      Licensing.put_test_override(:features, Map.put(features, :persistent_store, false))
      Limits.invalidate(tenant)

      assert :local = Limits.mode(tenant, @ref)
      :ok = Store.put(tenant, @ref, "k", 1, limits: limits())
      assert rows(tenant) == 0
    end

    test "a change of kind starts the store empty", %{tenant: tenant} do
      {:ok, config} =
        StoreConfig.create(%{tenant_id: tenant, name: "kept"}, authorize?: false, tenant: tenant)

      :ok = Store.put(tenant, @ref, "k", "memory", limits: limits())

      {:ok, config} =
        StoreConfig.update(config, %{kind: :persistent, read_cache_ms: 0},
          authorize?: false,
          tenant: tenant
        )

      assert :miss = Store.get(tenant, @ref, "k")
      :ok = Store.put(tenant, @ref, "k", "database", limits: limits())
      assert rows(tenant) == 1

      {:ok, _config} =
        StoreConfig.update(config, %{kind: :local}, authorize?: false, tenant: tenant)

      assert rows(tenant) == 0
      assert :miss = Store.get(tenant, @ref, "k")
    end

    test "persistent and its settings need the persistent_store licence",
         %{tenant: tenant, features: features} do
      user = TestHelpers.create_user()
      TestHelpers.create_membership(user, %{id: tenant}, "tenant_admin")
      Licensing.put_test_override(:features, Map.put(features, :persistent_store, false))

      for attrs <- [%{kind: :persistent}, %{when_full: :evict}, %{read_cache_ms: 0}] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 StoreConfig.create(Map.merge(%{tenant_id: tenant, name: "p"}, attrs),
                   actor: user,
                   tenant: tenant
                 ),
               inspect(attrs)
      end

      assert {:ok, _local} =
               StoreConfig.create(%{tenant_id: tenant, name: "p", kind: :local},
                 actor: user,
                 tenant: tenant
               )
    end
  end

  describe "through a Store step" do
    defp run_steps(tenant, steps) do
      pipeline =
        Map.merge(
          %{id: "p", name: "p", tenant_id: tenant},
          Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "p"})
        )

      request = %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}
      {result, _log} = ExUnit.CaptureLog.with_log(fn -> Runner.run_request(pipeline, request) end)
      result
    end

    defp store_step(settings),
      do: %{"id" => "s", "plugin" => "store", "settings" => Map.put(settings, "store", "kept")}

    test "an increment counts in the database, and store_full is caught by name",
         %{tenant: tenant} do
      persistent(tenant, %{max_entries: 1})

      increment =
        store_step(%{
          "operation" => "update",
          "key" => "hits",
          "mode" => "increment",
          "by" => 1,
          "create_if_missing" => true
        })

      for _ <- 1..3, do: assert(run_steps(tenant, [increment]).status == :cont)
      assert {:ok, 3, _meta} = Store.get(tenant, @ref, "hits")
      assert rows(tenant) == 1

      full = %{
        "id" => "try-1",
        "type" => "try",
        "steps" => [store_step(%{"operation" => "put", "key" => "second", "value" => "x"})],
        "catches" => [
          %{
            "errors" => ["store_full"],
            "then" => "continue",
            "steps" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [%{"type" => "headers", "set" => %{"X-Full" => "1"}}]
                }
              }
            ]
          }
        ]
      }

      result = run_steps(tenant, [full])
      assert result.status == :cont
      assert result.message.headers["X-Full"] == "1"
    end
  end
end
