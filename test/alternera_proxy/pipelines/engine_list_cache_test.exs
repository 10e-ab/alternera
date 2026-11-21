defmodule AlterneraProxy.Pipelines.EngineListCacheTest do
  @moduledoc """
  The interpreted cascade's list of a tenant's prepared pipelines lives in
  `:persistent_term`, named by the `{tenant_id, :pipelines}` row of
  `:pipelines_cache`, so a request reads it without copying it. The row
  stays the authority: deleting it is a miss, a clear erases the list, and
  a rebuilt list replaces the one before. A row holding a list itself is
  read as before.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Engine
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    tenant_id = create_tenant().id

    insert_pipeline(%{
      tenant_id: tenant_id,
      name: "Cached",
      host_pattern: "cached.example.com",
      enabled: true,
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]}
        }
      ]
    })

    # The insert's own invalidation, and anything cached before it.
    Pipelines.Cache.clear(tenant_id)
    on_exit(fn -> Engine.erase_pipelines(tenant_id) end)

    %{tenant_id: tenant_id}
  end

  defp terms(tenant_id) do
    for {{Engine, :pipelines, ^tenant_id, _n} = key, _list} <- :persistent_term.get(), do: key
  end

  defp row(tenant_id), do: :ets.lookup(:pipelines_cache, {tenant_id, :pipelines})

  test "a miss stores the list in a persistent term the row names", %{tenant_id: tenant_id} do
    assert Engine.cached_pipelines(tenant_id) == :miss

    [pipeline] = Engine.tenant_pipelines(tenant_id)
    assert [{_, {:persistent_term, key}}] = row(tenant_id)
    assert terms(tenant_id) == [key]
    assert Engine.cached_pipelines(tenant_id) == [pipeline]
  end

  test "a cached pipeline leaves out what no request reads", %{tenant_id: tenant_id} do
    [pipeline] = Engine.tenant_pipelines(tenant_id)

    for field <-
          ~w(__meta__ __metadata__ inserted_at updated_at step_outputs linked_exchange_snapshot)a,
        do: refute(Map.has_key?(pipeline, field), "#{field} is cached")

    refute Enum.any?(pipeline, fn {_field, value} -> match?(%Ash.NotLoaded{}, value) end)
    assert %{name: "Cached", host_pattern: "cached.example.com", compiled_pattern: _} = pipeline
    assert Pipelines.Runner.prepared?(pipeline)
  end

  test "a clear takes the row and keeps the one list a failed read falls back on",
       %{tenant_id: tenant_id} do
    _ = Engine.tenant_pipelines(tenant_id)
    assert [served] = terms(tenant_id)

    Pipelines.Cache.clear(tenant_id)

    assert row(tenant_id) == []
    assert terms(tenant_id) == [served]
    assert Engine.cached_pipelines(tenant_id) == :miss
  end

  test "a clear of every tenant erases the list too", %{tenant_id: tenant_id} do
    _ = Engine.tenant_pipelines(tenant_id)

    Pipelines.Cache.clear(:all)

    assert terms(tenant_id) == []
  end

  test "a rebuilt list replaces the one before", %{tenant_id: tenant_id} do
    _ = Engine.tenant_pipelines(tenant_id)
    [first] = terms(tenant_id)

    # An invalidation that deletes the row alone, as several do.
    :ets.delete(:pipelines_cache, {tenant_id, :pipelines})
    _ = Engine.tenant_pipelines(tenant_id)
    [{_, {:persistent_term, second}}] = row(tenant_id)
    assert second != first

    # The engine process erases the one before, off the request path.
    _ = Engine.get_stats()
    assert terms(tenant_id) == [second]
  end

  defp in_task(fun) do
    caller = self()

    Task.async(fn ->
      Sandbox.allow(AlterneraProxy.Repo, caller, self())
      fun.()
    end)
  end

  # After an invalidation every request in flight misses at once; each
  # reading the database for itself, and storing a list of its own, made
  # the misses feed themselves.
  test "a burst of misses reads the pipelines once and stores one list", %{tenant_id: tenant_id} do
    results =
      1..40
      |> Enum.map(fn _ -> in_task(fn -> Engine.tenant_pipelines(tenant_id) end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.all?(results, &match?([_], &1))

    # One list was ever stored, so there is nothing for the engine's sweep
    # to erase, before it runs or after.
    assert [{_, {:persistent_term, key}}] = row(tenant_id)
    assert terms(tenant_id) == [key]

    # All but the builder were handed the stored list itself, not one they
    # read and prepared.
    stored = :persistent_term.get(key)
    assert Enum.count(results, &:erts_debug.same(&1, stored)) == 39
    _ = Engine.get_stats()
    assert terms(tenant_id) == [key]
    assert :ets.lookup(:pipelines_cache, {tenant_id, :pipelines_storing}) == []
  end

  test "a request waits for the list another is building", %{tenant_id: tenant_id} do
    lock = {tenant_id, :pipelines_storing}
    :ets.insert(:pipelines_cache, {lock, self(), System.monotonic_time(:millisecond), make_ref()})
    waiter = in_task(fn -> Engine.tenant_pipelines(tenant_id) end)

    Process.sleep(20)
    assert Task.yield(waiter, 0) == nil

    # The builder stores its list and lets go.
    :ets.insert(:pipelines_cache, {{tenant_id, :pipelines}, [%{id: "built"}]})
    :ets.delete(:pipelines_cache, lock)
    assert Task.await(waiter) == [%{id: "built"}]
  end

  test "a clear drops the lock of a build in flight, and a waiter builds", %{tenant_id: tenant_id} do
    lock = {tenant_id, :pipelines_storing}
    :ets.insert(:pipelines_cache, {lock, self(), System.monotonic_time(:millisecond), make_ref()})
    waiter = in_task(fn -> Engine.tenant_pipelines(tenant_id) end)

    Process.sleep(20)
    Pipelines.Cache.clear(tenant_id)

    assert [%{name: "Cached"}] = Task.await(waiter)
    assert [{_, {:persistent_term, _key}}] = row(tenant_id)
    assert :ets.lookup(:pipelines_cache, lock) == []
  end

  # A save landing while the builder reads: the list it read may predate
  # the save, so it must not stand.
  test "a list read before a clear is not left in the cache", %{tenant_id: tenant_id} do
    handler = {__MODULE__, make_ref()}
    builder = self()

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      fn _event, _measurements, %{source: source}, _config ->
        if self() == builder and source == "pipelines", do: Pipelines.Cache.clear(tenant_id)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert [%{name: "Cached"}] = Engine.tenant_pipelines(tenant_id)
    :telemetry.detach(handler)

    assert row(tenant_id) == []
    assert terms(tenant_id) == []
    assert :ets.lookup(:pipelines_cache, {tenant_id, :pipelines_storing}) == []
  end

  # The host index is built from the list `tenant_pipelines/1` hands back,
  # which on a miss may be one no cache row stands for (a builder whose list
  # a save withdrew, a waiter that built its own): an index from it is used
  # for the request and not kept.
  describe "the host index" do
    defp index_row(tenant_id),
      do: :ets.lookup(:pipelines_cache, {tenant_id, :host_has_pipelines, :index})

    test "built by the request that stored the list, it is kept", %{tenant_id: tenant_id} do
      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant_id, "cached.example.com") ==
               :has_pipelines

      assert [_] = index_row(tenant_id)
    end

    test "built from the cached list on a hit, it is kept", %{tenant_id: tenant_id} do
      :ets.insert(
        :pipelines_cache,
        {{tenant_id, :pipelines}, [%{id: "other", host_pattern: "x"}]}
      )

      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant_id, :pipelines}) end)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant_id, "x") == :has_pipelines
      assert [_] = index_row(tenant_id)
    end

    test "built from a list a waiter read for itself, it is not kept", %{tenant_id: tenant_id} do
      # Another builder holds the lock and never stores: after its wait this
      # request reads a list of its own, which no cache row stands for.
      lock = {tenant_id, :pipelines_storing}

      :ets.insert(
        :pipelines_cache,
        {lock, self(), System.monotonic_time(:millisecond), make_ref()}
      )

      on_exit(fn -> :ets.delete(:pipelines_cache, lock) end)

      assert Pipelines.Evaluator.has_pipelines_for_host?(tenant_id, "cached.example.com") ==
               :has_pipelines

      assert index_row(tenant_id) == []
    end

    test "one built from a list a clear withdrew is not kept", %{tenant_id: tenant_id} do
      handler = {__MODULE__, make_ref()}
      builder = self()

      :telemetry.attach(
        handler,
        [:alternera_proxy, :repo, :query],
        fn _event, _measurements, %{source: source}, _config ->
          if self() == builder and source == "pipelines", do: Pipelines.Cache.clear(tenant_id)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      _ = Pipelines.Evaluator.has_pipelines_for_host?(tenant_id, "cached.example.com")
      :telemetry.detach(handler)

      assert row(tenant_id) == []
      assert index_row(tenant_id) == []
    end
  end

  test "a row holding the list itself is read as before", %{tenant_id: tenant_id} do
    :ets.insert(:pipelines_cache, {{tenant_id, :pipelines}, [%{id: "listed"}]})
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant_id, :pipelines}) end)

    assert Engine.cached_pipelines(tenant_id) == [%{id: "listed"}]
  end
end
