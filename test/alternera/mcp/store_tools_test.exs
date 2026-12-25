defmodule Alternera.Mcp.StoreToolsTest do
  @moduledoc """
  The MCP pipeline-store tools (spec 062, T022): list, read, delete and
  clear entries on this instance, set a store's settings, and never return
  a secret store's values; writes need a tenant admin's or a developer's key.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.CacheEntryFixtures
  alias Alternera.Mcp.StoreTools
  alias Alternera.Pipelines.PluginStore
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.StoreConfig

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
    features = Application.get_env(:alternera, :features, %{})

    Alternera.Licensing.put_test_override(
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

  test "a cache container's $cache/ entry reads as JSON, on every path that reads it", %{
    viewer: viewer,
    tenant: t
  } do
    key = "$cache/sales-classification-nodes/SALESCLASSIFICATIONS"
    ref = {:named, "erp-sapi"}

    CacheEntryFixtures.put_container_entry!(t.id, "erp-sapi", key)

    assert {:ok, entry} = run(:get_store_entry, %{store: "erp-sapi", key: key}, viewer, t)
    assert entry.found and entry.kind == :cache
    json = entry |> Jason.encode!() |> Jason.decode!()

    delta = json["value"]["phases"]["request"]
    assert json["value"]["result"] == "cont"
    assert delta["last_value"] == ["set", %{"b" => 1, "a" => [2, 3]}]
    assert delta["heads"]["msg"]["headers"] == [["delete", "X-Old", nil], ["set", "X-New", "n"]]
    # A gzipped body is not UTF-8: its size is shown instead.
    assert delta["body"]["body"] == %{
             "binary_bytes" => byte_size(CacheEntryFixtures.gzipped_body())
           }

    # A Store step's get and list, and Lua's store.get and store.list, see
    # plain data with the ordered object kept in order.
    assert {:ok, value, _meta} = Store.get(t.id, ref, key)

    assert ["set", %Jason.OrderedObject{values: [{"b", 1}, {"a", [2, 3]}]}] =
             value["phases"]["request"]["last_value"]

    assert Store.plain(value) == :ok
    assert {:ok, %{value: ^value}} = PluginStore.get(t.id, "erp-sapi", key)

    assert {:ok, [%{key: ^key, value: ^value}], _meta} =
             Store.entries(t.id, ref, prefix: "$cache/")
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

  test "delete and clear need a tenant admin or a developer", %{
    admin: admin,
    viewer: viewer,
    tenant: t
  } do
    assert {:error, _forbidden} =
             run(:delete_store_entry, %{store: "counters", key: "hits"}, viewer, t)

    assert {:error, _forbidden} = run(:clear_store, %{store: "tokens"}, viewer, t)

    assert {:ok, %{deleted: true}} =
             run(:delete_store_entry, %{store: "counters", key: "hits"}, admin, t)

    developer = member_with_key(t, :developer)
    assert {:ok, %{deleted: 1}} = run(:clear_store, %{store: "tokens"}, developer, t)

    assert {:ok, %{config: %{max_entries: 7}}} =
             run(:update_store_config, %{store: "s", max_entries: 7}, developer, t)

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

  test "only a tenant admin moves a store's secret mark", %{admin: admin, tenant: t} do
    developer = member_with_key(t, :developer)

    {:ok, _} =
      StoreConfig.upsert(t.id, "tokens", %{secret: true}, authorize?: false, tenant: t.id)

    assert {:ok, %{secret: true} = hidden} =
             run(:get_store_entry, %{store: "tokens", key: "partner"}, developer, t)

    refute Map.has_key?(hidden, :value)

    assert {:error, error} =
             run(:update_store_config, %{store: "tokens", secret: false}, developer, t)

    assert Exception.message(error) =~
             "Only a tenant admin changes whether store tokens is secret"

    assert {:error, _refused} =
             run(:update_store_config, %{store: "fresh", secret: true}, developer, t)

    # The other settings of a secret store stay a developer's, and the
    # mark stays on.
    assert {:ok, %{config: %{max_entries: 4, secret: true}}} =
             run(:update_store_config, %{store: "tokens", max_entries: 4}, developer, t)

    assert {:ok, %{config: %{secret: true}}} =
             run(:update_store_config, %{store: "tokens", secret: true}, developer, t)

    assert {:ok, %{secret: true}} =
             run(:get_store_entry, %{store: "tokens", key: "partner"}, developer, t)

    assert {:ok, %{config: %{secret: false}}} =
             run(:update_store_config, %{store: "tokens", secret: false}, admin, t)
  end

  test "another tenant's stores are not visible", %{tenant: t} do
    other = create_tenant()
    other_admin = member_with_key(other, :tenant_admin)

    assert {:ok, %{stores: []}} = run(:list_stores, %{}, other_admin, other)

    assert {:ok, %{found: false}} =
             run(:get_store_entry, %{store: "counters", key: "hits"}, other_admin, other)

    assert {:ok, 3, _} = Store.get(t.id, {:named, "counters"}, "hits")
  end

  test "an entry whose kind is not known is made plain as a cache entry is", %{tenant: t} do
    key = "$cache/c/k"
    CacheEntryFixtures.put_container_entry!(t.id, "erp-sapi", key)

    # As a node that sends no kind answers a listing: the stored value alone.
    assert {:ok, %{kind: :cache, value: stored}} = Store.lookup(t.id, {:named, "erp-sapi"}, key)
    plain = Store.Readable.plain(:unknown, stored)

    assert plain == Store.Readable.plain(:cache, stored)
    assert Store.plain(plain) == :ok

    # A listing that is not of `$cache/` alone goes through every node's
    # answer and the merge, and gives the same.
    assert {:ok, [%{key: ^key, value: ^plain}], _meta} = Store.entries(t.id, {:named, "erp-sapi"})
  end

  test "a term with no plain form shows as its inspect" do
    ref = make_ref()
    assert Store.Readable.plain(:cache, %{handle: ref}) == %{"handle" => inspect(ref)}
    assert Store.plain(Store.Readable.plain(:cache, %{pid: self()})) == :ok
    assert Store.Readable.json(:cache, [1, 2 | :tail]) == [1, 2, "tail"]
  end

  test "no two non-string keys merge, and a struct whose to_string raises shows its fields" do
    plain = Store.Readable.plain(:cache, %{1 => :a, :"1" => :b, "1" => :c})
    assert map_size(plain) == 3
    assert plain["1"] == "c"
    assert Enum.sort(Map.values(plain)) == ["a", "b", "c"]

    assert Store.Readable.plain(:cache, %Alternera.CacheEntryFixtures.Unprintable{n: 1}) ==
             %{"n" => 1}
  end

  test "an atom key never takes the place of a string key with its text" do
    assert Store.Readable.plain(:cache, %{:x => 1, "x" => 2, y: {:set, :unset}}) ==
             %{"x" => 2, ":x" => 1, "y" => ["set", "unset"]}

    assert Store.Readable.json(:cache, %{
             at: ~U[2026-11-13 10:00:00Z],
             uri: URI.parse("http://h/p")
           }) ==
             %{"at" => "2026-11-13T10:00:00Z", "uri" => "http://h/p"}
  end
end
