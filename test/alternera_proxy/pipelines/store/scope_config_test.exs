defmodule AlterneraProxy.Pipelines.Store.ScopeConfigTest do
  # Spec 067 (T002, research R4): a scoped tenant reads its limits, its
  # secret flags and its store settings from the tenant it was made for.
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Pipelines.Store.Scope
  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.Settings

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    Limits.invalidate(tenant.id)
    %{tenant: tenant, scoped: Scope.new(tenant.id)}
  end

  test "limits and the secret flag come from the tenant's StoreConfig", %{tenant: t, scoped: s} do
    {:ok, _} =
      StoreConfig.upsert(t.id, "s", %{default_ttl_seconds: 10, max_entries: 50, secret: true},
        authorize?: false,
        tenant: t.id
      )

    assert %{ttl_ms: 10_000, max_entries: 50, secret: true} = Limits.resolve(s, {:named, "s"})
    assert Limits.secret?(s, {:named, "s"})
    refute Limits.secret?(s, {:named, "other"})
  end

  test "store settings come from the tenant", %{tenant: t, scoped: s} do
    assert Store.settings(s) == Settings.store_settings(t.id)
    assert Store.settings(t.id) == Settings.store_settings(t.id)
  end

  test "a write without explicit limits resolves them from the tenant", %{tenant: t, scoped: s} do
    {:ok, _} =
      StoreConfig.upsert(t.id, "small", %{max_entries: 1},
        authorize?: false,
        tenant: t.id
      )

    :ok = Store.put(s, {:named, "small"}, "a", 1)
    :ok = Store.put(s, {:named, "small"}, "b", 2)

    assert Store.stats(s, {:named, "small"}).entries == 1
    assert :miss = Store.get(t.id, {:named, "small"}, "b")
  end
end
