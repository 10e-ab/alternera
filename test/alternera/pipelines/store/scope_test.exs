defmodule Alternera.Pipelines.Store.ScopeTest do
  # Spec 067 (T002, research R4): a pipeline test run's private store is the
  # real store under a scoped tenant key. Its rows, counters and eviction
  # are its own; nothing it does reaches the tenant's stores. Every test
  # uses a fresh tenant id and passes its limits, so nothing reads the
  # database.
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.Store.Sweeper
  alias Alternera.Pipelines.Store.Table

  setup do
    tenant = Ecto.UUID.generate()
    %{tenant: tenant, scoped: Scope.new(tenant), limits: Limits.new(%{})}
  end

  defp ref(name \\ "s"), do: {:named, name}

  describe "the scoped tenant key" do
    test "names its tenant and is told apart from it", %{tenant: t, scoped: s} do
      assert Scope.scoped?(s)
      refute Scope.scoped?(t)
      assert Scope.config_tenant(s) == t
      assert Scope.config_tenant(t) == t
      refute Scope.new(t) == s
    end

    test "remembers when it was made", %{tenant: t} do
      assert Scope.created_ms(Scope.new(t, 1_000)) == 1_000
      assert Scope.created_ms(t) == nil
    end
  end

  describe "a draft's key" do
    test "is one for the hour, and stands until the hour is over", %{tenant: t} do
      hour = 3_600_000
      scoped = Scope.draft(t, "a-draft", 5 * hour + 1)

      assert scoped == Scope.draft(t, "a-draft", 6 * hour - 1)
      refute scoped == Scope.draft(t, "a-draft", 6 * hour)
      refute scoped == Scope.draft(t, "other", 5 * hour + 1)

      assert Scope.created_ms(scoped) == 6 * hour
      assert Scope.scoped?(scoped)
      assert Scope.draft?(scoped)
      assert Scope.config_tenant(scoped) == t
      refute Scope.draft?(Scope.new(t))
      refute Scope.draft?(t)
    end
  end

  describe "isolation" do
    test "a scoped write is invisible to the tenant, and the other way round",
         %{tenant: t, scoped: s, limits: limits} do
      :ok = Store.put(t, ref(), "k", "live", limits: limits)
      :ok = Store.put(s, ref(), "k", "run", limits: limits)

      assert {:ok, "live", _meta} = Store.get(t, ref(), "k")
      assert {:ok, "run", _meta} = Store.get(s, ref(), "k")

      :ok = Store.put(s, ref("only-run"), "k", 1, limits: limits)
      # Listed first: a read of the tenant's own store counts a miss there.
      refute Enum.any?(Store.list_stores(t), &(&1.ref == ref("only-run")))
      assert :miss = Store.get(t, ref("only-run"), "k")
    end

    test "the tenant's counters do not move", %{tenant: t, scoped: s, limits: limits} do
      :ok = Store.put(t, ref(), "k", "live", limits: limits)
      {:ok, "live", _meta} = Store.get(t, ref(), "k")
      before = {Store.stats(t, ref()), Store.tenant_stats(t)}

      :ok = Store.put(s, ref(), "k", "run", limits: limits)

      {:ok, 1, _meta} =
        Store.update(s, ref(), "n", {:increment, 1}, create_if_missing: true, limits: limits)

      :miss = Store.get(s, ref(), "absent")
      {:ok, true} = Store.delete(s, ref(), "k")

      assert {Store.stats(t, ref()), Store.tenant_stats(t)} == before
    end

    test "a full scope never evicts the tenant's entries, nor the tenant the scope's",
         %{tenant: t, scoped: s} do
      limits = Limits.new(%{tenant_max_entries: 2, max_entries: 2})

      :ok = Store.put(t, ref(), "a", 1, limits: limits)
      :ok = Store.put(t, ref(), "b", 2, limits: limits)

      for k <- ~w(x y z), do: :ok = Store.put(s, ref(), k, k, limits: limits)

      assert {:ok, 1, _meta} = Store.get(t, ref(), "a")
      assert {:ok, 2, _meta} = Store.get(t, ref(), "b")
      assert Store.tenant_stats(s).entries == 2

      :ok = Store.put(t, ref(), "c", 3, limits: limits)
      assert {:ok, "y", _meta} = Store.get(s, ref(), "y")
      assert {:ok, "z", _meta} = Store.get(s, ref(), "z")
    end

    test "dropping the scope leaves no row, index entry or counter behind",
         %{tenant: t, scoped: s, limits: limits} do
      :ok = Store.put(t, ref(), "k", "live", limits: limits)
      :ok = Store.put(s, ref(), "k", "run", limits: limits)
      :ok = Store.put(s, {:private, "p", "v1", "c"}, "k", "cached", limits: limits, kind: :cache)

      :ok = Store.drop_tenant(s)

      assert :ets.match_object(Table.entries(), {{s, :_, :_}, :_, :_, :_, :_, :_}) == []
      assert :ets.match_object(Table.by_store(), {{s, :_, :_}, :_}) == []
      assert :ets.match_object(Table.by_tenant(), {{s, :_}, :_, :_}) == []
      assert :ets.match_object(Table.stats(), {{s, :_}, :_, :_, :_, :_, :_, :_, :_}) == []
      assert :ets.match_object(Table.reads(), {{{s, :_}, :_}, :_, :_, :_}) == []
      assert {:ok, "live", _meta} = Store.get(t, ref(), "k")
    end
  end

  describe "a scope a crashed run left behind (T006)" do
    test "is dropped once older than 10 minutes; a younger one stays",
         %{tenant: t, limits: limits} do
      now = System.system_time(:millisecond)
      stale = Scope.new(t, now - 11 * 60_000)
      young = Scope.new(t, now - 9 * 60_000)
      :ok = Store.put(stale, ref(), "k", 1, limits: limits)
      :ok = Store.put(young, ref(), "k", 1, limits: limits)
      :ok = Store.put(t, ref(), "k", 1, limits: limits)

      :ok = Sweeper.drop_stale_scopes(now)

      # Counters first: the read below counts a miss.
      assert :ets.match_object(Table.stats(), {{stale, :_}, :_, :_, :_, :_, :_, :_, :_}) == []
      assert :miss = Store.get(stale, ref(), "k")
      assert {:ok, 1, _meta} = Store.get(young, ref(), "k")
      assert {:ok, 1, _meta} = Store.get(t, ref(), "k")
    end
  end

  describe "the version sweep (spec 062 R4)" do
    # A run prepares its pipelines itself, at a version the engine may not
    # hold: the sweep that drops a container's entries of another version
    # must pass a scope by, even one the engine's cache has a list for.
    test "never drops a running test's private entries", %{tenant: t, scoped: s, limits: limits} do
      pipeline_id = Ecto.UUID.generate()
      run_ref = {:private, pipeline_id, "draft", "own"}
      old_ref = {:private, pipeline_id, "old", "own"}

      for key <- [t, s] do
        :ets.insert(
          :pipelines_cache,
          {{key, :pipelines}, [%{id: pipeline_id, cache_version: "now"}]}
        )
      end

      on_exit(fn -> for key <- [t, s], do: :ets.delete(:pipelines_cache, {key, :pipelines}) end)

      :ok = Store.put(s, run_ref, "k", "run", limits: limits)
      :ok = Store.put(t, old_ref, "k", "old", limits: limits)

      :ok = Sweeper.sweep_loaded_versions(:all)

      assert {:ok, "run", _meta} = Store.get(s, run_ref, "k")
      # The sweep ran: the tenant's own entry of an old version is gone.
      refute Enum.any?(Store.list_stores(t), &(&1.ref == old_ref))
    end
  end

  describe "a seed's age" do
    test ":age_ms makes an entry that old", %{scoped: s, limits: limits} do
      :ok = Store.put(s, ref(), "k", 1, age_ms: 59_000, limits: limits)
      assert {:ok, 1, %{age_s: 59}} = Store.get(s, ref(), "k")
    end

    test "the ttl runs from the entry's age", %{scoped: s, limits: limits} do
      :ok = Store.put(s, ref(), "young", 1, age_ms: 59_000, ttl_ms: 60_000, limits: limits)
      :ok = Store.put(s, ref(), "old", 1, age_ms: 60_500, ttl_ms: 60_000, limits: limits)

      assert {:ok, 1, %{age_s: 59}} = Store.get(s, ref(), "young")
      assert :miss = Store.get(s, ref(), "old")
    end

    test "a negative or non-integer age is refused", %{scoped: s, limits: limits} do
      assert {:error, :store_invalid_value} =
               Store.put(s, ref(), "k", 1, age_ms: -1, limits: limits)

      assert {:error, :store_invalid_value} =
               Store.put(s, ref(), "k", 1, age_ms: "1", limits: limits)
    end
  end
end
