defmodule Alternera.Resources.CacheTest do
  @moduledoc """
  The lookup cache (spec 069, FR-032, T047), on the finance package:
  `finance.currency` is cached (300 s), `finance.unit_of_measure` is not.
  The cache's tables are the node's, so the file runs alone.
  """

  # async: false — the cache's ETS tables are the node's.
  use Alternera.DataCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Resources.Cache
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry

  @entries :alternera_resource_cache

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    test_pid = self()
    handler = "resource-cache-test-#{System.unique_integer([:positive])}"

    # Counts this process's queries; `on_query`, when set, runs inside one
    # (a write that lands while a load is reading).
    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
      fn _event, _measurements, _metadata, _config ->
        if self() == test_pid do
          Process.put(:queries, Process.get(:queries, 0) + 1)

          case Process.delete(:on_query) do
            nil -> :ok
            fun -> fun.()
          end
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{tenant_id: tenant.id, ctx: %{tenant_id: tenant.id, actor: admin}}
  end

  defp queries(fun) do
    Process.put(:queries, 0)
    result = fun.()
    {result, Process.get(:queries, 0)}
  end

  defp currency!(ctx, code) do
    {:ok, record} =
      Records.create(Registry.get("finance.currency"), ctx, %{code: code, name: "C #{code}"})

    record
  end

  test "a hit is served without a database query", %{tenant_id: tenant_id, ctx: ctx} do
    currency!(ctx, "SEK")

    {{:ok, %{"code" => "SEK", "name" => "C SEK", "decimals" => 2}}, first} =
      queries(fn -> Cache.lookup(tenant_id, "finance.currency", "SEK") end)

    assert first > 0

    assert {{:ok, %{"code" => "SEK"}}, 0} =
             queries(fn -> Cache.lookup(tenant_id, "finance.currency", "SEK") end)
  end

  test "a miss is cached, and a create of the key drops it", %{tenant_id: tenant_id, ctx: ctx} do
    assert {:not_found, n} = queries(fn -> Cache.lookup(tenant_id, "finance.currency", "NOK") end)
    assert n > 0
    assert {:not_found, 0} = queries(fn -> Cache.lookup(tenant_id, "finance.currency", "NOK") end)

    currency!(ctx, "NOK")
    assert {:ok, %{"code" => "NOK"}} = Cache.lookup(tenant_id, "finance.currency", "NOK")
  end

  test "an update drops the old key and the new one", %{tenant_id: tenant_id, ctx: ctx} do
    sek = currency!(ctx, "SEK")
    assert {:ok, _} = Cache.lookup(tenant_id, "finance.currency", "SEK")
    assert :not_found = Cache.lookup(tenant_id, "finance.currency", "SKK")

    {:ok, _} = Records.update(Registry.get("finance.currency"), ctx, sek, %{code: "SKK"})

    assert :not_found = Cache.lookup(tenant_id, "finance.currency", "SEK")
    assert {:ok, %{"code" => "SKK"}} = Cache.lookup(tenant_id, "finance.currency", "SKK")
  end

  test "changed/3 drops the key here and broadcasts it", %{tenant_id: tenant_id, ctx: ctx} do
    currency!(ctx, "SEK")
    assert {:ok, _} = Cache.lookup(tenant_id, "finance.currency", "SEK")
    assert :ets.lookup(@entries, {tenant_id, "finance.currency", "SEK"}) != []

    # broadcast_from skips the sender, so another process listens.
    test_pid = self()

    spawn_link(fn ->
      Phoenix.PubSub.subscribe(Alternera.PubSub, Cache.topic())
      send(test_pid, :subscribed)

      receive do
        message -> send(test_pid, {:heard, message})
      end
    end)

    assert_receive :subscribed
    :ok = Cache.changed(tenant_id, "finance.currency", "SEK")

    assert :ets.lookup(@entries, {tenant_id, "finance.currency", "SEK"}) == []

    assert_receive {:heard,
                    {:resource_cache_drop, node, {:key, {^tenant_id, "finance.currency", "SEK"}}}}

    assert node == node()
  end

  test "a load that a write races is not stored", %{tenant_id: tenant_id, ctx: ctx} do
    currency!(ctx, "SEK")

    # The write's drop lands while the load is reading the database.
    Process.put(:on_query, fn -> Cache.changed(tenant_id, "finance.currency", "SEK") end)
    assert {:ok, _} = Cache.lookup(tenant_id, "finance.currency", "SEK")

    assert :ets.lookup(@entries, {tenant_id, "finance.currency", "SEK"}) == []
    assert {{:ok, _}, n} = queries(fn -> Cache.lookup(tenant_id, "finance.currency", "SEK") end)
    assert n > 0
  end

  test "an entry expires after the resource's ttl_ms", %{tenant_id: tenant_id, ctx: ctx} do
    currency!(ctx, "SEK")
    assert {:ok, _} = Cache.lookup(tenant_id, "finance.currency", "SEK")

    # As if its 300 s had passed.
    key = {tenant_id, "finance.currency", "SEK"}
    :ets.update_element(@entries, key, {3, System.monotonic_time(:millisecond) - 1})

    assert {{:ok, _}, n} = queries(fn -> Cache.lookup(tenant_id, "finance.currency", "SEK") end)
    assert n > 0
  end

  test "a read that fails answers the copy that has expired, and nothing without one", %{
    tenant_id: tenant_id,
    ctx: ctx
  } do
    currency!(ctx, "SEK")
    currency!(ctx, "NOK")
    assert {:ok, sek} = Cache.lookup(tenant_id, "finance.currency", "SEK")

    key = {tenant_id, "finance.currency", "SEK"}
    :ets.update_element(@entries, key, {3, System.monotonic_time(:millisecond) - 1})

    # Every read of it fails; the test's transaction takes this back.
    Alternera.Repo.query!("ALTER TABLE resources_finance.currencies RENAME TO currencies_gone")

    raise_module_level(Cache, :error)

    log =
      capture_log(fn ->
        assert Cache.lookup(tenant_id, "finance.currency", "SEK") == {:ok, sek}
        assert {:error, _} = Cache.lookup(tenant_id, "finance.currency", "NOK")
      end)

    assert log =~ "Resource lookup of finance.currency"
  end

  test "offline, a copy that has expired answers without a read, and nothing else does", %{
    tenant_id: tenant_id,
    ctx: ctx
  } do
    currency!(ctx, "SEK")
    currency!(ctx, "NOK")
    assert {:ok, sek} = Cache.lookup(tenant_id, "finance.currency", "SEK")
    key = {tenant_id, "finance.currency", "SEK"}
    :ets.update_element(@entries, key, {3, System.monotonic_time(:millisecond) - 1})

    Alternera.Repo.wait_for_connection(false)
    on_exit(fn -> Alternera.Repo.wait_for_connection(true) end)

    assert queries(fn -> Cache.lookup(tenant_id, "finance.currency", "SEK") end) ==
             {{:ok, sek}, 0}

    raise_module_level(Cache, :error)

    log =
      capture_log(fn ->
        assert queries(fn -> Cache.lookup(tenant_id, "finance.currency", "NOK") end) ==
                 {{:error, :database_offline}, 0}
      end)

    assert log =~ "the database is offline"
  end

  test "offline, resources with a database of their own are still read", %{
    tenant_id: tenant_id,
    ctx: ctx
  } do
    currency!(ctx, "SEK")
    assert {:ok, _sek} = Cache.lookup(tenant_id, "finance.currency", "SEK")
    key = {tenant_id, "finance.currency", "SEK"}
    :ets.update_element(@entries, key, {3, System.monotonic_time(:millisecond) - 1})

    # Its own repo, which is not started here: the error shows that it was asked.
    repo = Alternera.Resource.Repo
    config = Application.get_env(:alternera_resource_sdk, repo)
    shared = repo.put_dynamic_repo(repo)

    Application.put_env(
      :alternera_resource_sdk,
      repo,
      Keyword.put(config, :database, "elsewhere")
    )

    Alternera.Repo.wait_for_connection(false)

    on_exit(fn ->
      Application.put_env(:alternera_resource_sdk, repo, config)
      Alternera.Repo.wait_for_connection(true)
    end)

    assert_raise Ash.Error.Unknown, ~r/Alternera.Resource.Repo because it was not started/, fn ->
      Cache.lookup(tenant_id, "finance.currency", "SEK")
    end

    repo.put_dynamic_repo(shared)
  end

  test "a resource with cache off is never kept, and every lookup reads the database", %{
    tenant_id: tenant_id,
    ctx: ctx
  } do
    {:ok, _} =
      Records.create(Registry.get("finance.unit_of_measure"), ctx, %{code: "KG", name: "Kilogram"})

    for _ <- 1..2 do
      assert {{:ok, %{"code" => "KG"}}, n} =
               queries(fn -> Cache.lookup(tenant_id, "finance.unit_of_measure", "KG") end)

      assert n > 0
    end

    assert :ets.match(@entries, {{tenant_id, "finance.unit_of_measure", :_}, :_, :_}) == []
  end

  test ":all drops every key of the resource in the tenant", %{tenant_id: tenant_id, ctx: ctx} do
    currency!(ctx, "SEK")
    currency!(ctx, "EUR")
    assert {:ok, _} = Cache.lookup(tenant_id, "finance.currency", "SEK")
    assert {:ok, _} = Cache.lookup(tenant_id, "finance.currency", "EUR")

    :ok = Cache.changed(tenant_id, "finance.currency", :all)
    assert :ets.match(@entries, {{tenant_id, "finance.currency", :_}, :_, :_}) == []
  end

  test "an unknown resource or one without a lookup key is an error", %{tenant_id: tenant_id} do
    assert {:error, :unknown_resource} = Cache.lookup(tenant_id, "finance.nope", "x")
  end
end
