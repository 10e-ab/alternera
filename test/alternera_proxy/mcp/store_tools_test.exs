defmodule AlterneraProxy.Mcp.StoreToolsTest do
  @moduledoc """
  The MCP pipeline-store tools (spec 062, T022): list, read, delete and
  clear entries on this instance, set a store's settings, and never return
  a secret store's values; writes need a tenant admin's key.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.StoreTools
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.StoreConfig

  setup do
    tenant = create_tenant()

    :ok =
      Store.put(tenant.id, {:named, "tokens"}, "partner", "s3cr3t", limits: Store.Limits.new(%{}))

    :ok = Store.put(tenant.id, {:named, "counters"}, "hits", 3, limits: Store.Limits.new(%{}))

    {:ok,
     tenant: tenant,
     admin: member_with_key(tenant, :tenant_admin),
     viewer: member_with_key(tenant, :log_viewer)}
  end

  defp run(action, args, actor, tenant) do
    StoreTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "list_stores names the instance and every store with its counters", %{
    admin: admin,
    tenant: t
  } do
    {:ok, _} =
      StoreConfig.upsert(t.id, "configured", %{max_entries: 10}, authorize?: false, tenant: t.id)

    assert {:ok, result} = run(:list_stores, %{}, admin, t)
    assert is_binary(result.instance)
    assert result.note =~ "this proxy instance"
    assert Enum.map(result.stores, & &1.name) == ["configured", "counters", "tokens"]

    counters = Enum.find(result.stores, &(&1.name == "counters"))
    assert counters.stats.entries == 1
    assert %{max_entries: 10} = Enum.find(result.stores, &(&1.name == "configured")).config
  end

  test "list_stores says how each store keeps its entries", %{admin: admin, tenant: t} do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.merge(features, %{synchronized_store: true, persistent_store: true})
    )

    for {name, kind} <- [{"shared", :synchronized}, {"kept", :persistent}] do
      {:ok, _} = StoreConfig.upsert(t.id, name, %{kind: kind}, authorize?: false, tenant: t.id)
    end

    assert {:ok, result} = run(:list_stores, %{}, admin, t)
    assert result.note =~ "A local store"
    notes = Map.new(result.stores, &{&1.name, &1.note})

    assert notes["counters"] =~ "on this proxy instance only"
    assert notes["shared"] =~ "A synchronized store"
    assert notes["kept"] =~ "in the database"
    refute notes["kept"] =~ "this proxy instance only"
  end

  test "get_store_entry returns a value, but not a secret store's", %{viewer: viewer, tenant: t} do
    assert {:ok, %{found: true, value: 3}} =
             run(:get_store_entry, %{store: "counters", key: "hits"}, viewer, t)

    {:ok, _} =
      StoreConfig.upsert(t.id, "tokens", %{secret: true}, authorize?: false, tenant: t.id)

    assert {:ok, entry} = run(:get_store_entry, %{store: "tokens", key: "partner"}, viewer, t)
    assert entry.found and entry.secret
    refute Map.has_key?(entry, :value)
  end

  test "list_store_keys pages through a store", %{viewer: viewer, tenant: t} do
    for n <- 1..5,
        do: :ok = Store.put(t.id, {:named, "many"}, "k#{n}", n, limits: Store.Limits.new(%{}))

    assert {:ok, %{keys: first, next: next}} =
             run(:list_store_keys, %{store: "many", limit: 3}, viewer, t)

    assert Enum.map(first, & &1.key) == ["k1", "k2", "k3"]

    assert {:ok, %{keys: rest, next: nil}} =
             run(:list_store_keys, %{store: "many", limit: 3, after: next}, viewer, t)

    assert Enum.map(rest, & &1.key) == ["k4", "k5"]
  end

  test "delete and clear need a tenant admin", %{admin: admin, viewer: viewer, tenant: t} do
    assert {:error, _forbidden} =
             run(:delete_store_entry, %{store: "counters", key: "hits"}, viewer, t)

    assert {:ok, %{deleted: true}} =
             run(:delete_store_entry, %{store: "counters", key: "hits"}, admin, t)

    assert {:ok, %{deleted: 1}} = run(:clear_store, %{store: "tokens"}, admin, t)
    assert :miss = Store.get(t.id, {:named, "tokens"}, "partner")
  end

  test "update_store_config changes only what it is given", %{
    admin: admin,
    viewer: viewer,
    tenant: t
  } do
    assert {:error, _forbidden} =
             run(:update_store_config, %{store: "s", max_entries: 5}, viewer, t)

    assert {:ok, %{config: %{max_entries: 5, secret: false}}} =
             run(:update_store_config, %{store: "s", max_entries: 5}, admin, t)

    assert {:ok, %{config: %{max_entries: 5, secret: true}}} =
             run(:update_store_config, %{store: "s", secret: true}, admin, t)
  end

  test "another tenant's stores are not visible", %{tenant: t} do
    other = create_tenant()
    other_admin = member_with_key(other, :tenant_admin)

    assert {:ok, %{stores: []}} = run(:list_stores, %{}, other_admin, other)

    assert {:ok, %{found: false}} =
             run(:get_store_entry, %{store: "counters", key: "hits"}, other_admin, other)

    assert {:ok, 3, _} = Store.get(t.id, {:named, "counters"}, "hits")
  end
end
