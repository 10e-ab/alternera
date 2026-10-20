defmodule ReactiveProxy.Pipelines.Store.LimitsTest do
  # Spec 062 (T003): container limits, then the StoreConfig row, then the
  # tenant's settings, then the defaults; tenant caps bound the rest.
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Pipelines.Store.Limits
  alias ReactiveProxy.Pipelines.StoreConfig
  alias ReactiveProxy.Settings.Defaults

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    Limits.invalidate(tenant.id)
    %{tenant: tenant}
  end

  defp update_tenant!(tenant, attrs) do
    tenant
    |> Ash.Changeset.for_update(:update_store, attrs)
    |> Ash.update!(authorize?: false)

    ReactiveProxy.SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
    )
  end

  test "with nothing set, the defaults", %{tenant: t} do
    limits = Limits.resolve(t.id, {:named, "s"})

    assert limits.ttl_ms == Defaults.store_default_ttl_seconds() * 1000
    assert limits.max_entries == Defaults.store_max_entries()
    assert limits.max_value_bytes == Defaults.store_max_value_bytes()
    assert limits.max_bytes == Defaults.store_tenant_max_bytes()
    refute limits.secret
  end

  test "the tenant's settings, then the store's row, then the container", %{tenant: t} do
    update_tenant!(t, %{store_default_ttl_seconds: 60, store_max_entries: 500})
    assert %{ttl_ms: 60_000, max_entries: 500} = Limits.resolve(t.id, {:named, "s"})

    {:ok, _} =
      StoreConfig.upsert(t.id, "s", %{default_ttl_seconds: 10, max_entries: 50, secret: true},
        authorize?: false,
        tenant: t.id
      )

    assert %{ttl_ms: 10_000, max_entries: 50, secret: true} = Limits.resolve(t.id, {:named, "s"})

    # Another store keeps the tenant's values.
    assert %{ttl_ms: 60_000, max_entries: 500, secret: false} =
             Limits.resolve(t.id, {:named, "other"})

    assert %{ttl_ms: 5_000, max_entries: 7} =
             Limits.resolve(t.id, {:named, "s"}, %{"ttl" => 5, "max_entries" => 7})
  end

  test "a ttl of 0 never expires", %{tenant: t} do
    {:ok, _} =
      StoreConfig.upsert(t.id, "forever", %{default_ttl_seconds: 0},
        authorize?: false,
        tenant: t.id
      )

    assert %{ttl_ms: :infinity} = Limits.resolve(t.id, {:named, "forever"})
  end

  test "the tenant caps bound a store's own limits", %{tenant: t} do
    update_tenant!(t, %{store_tenant_max_bytes: 2_000_000, store_tenant_max_entries: 100})

    {:ok, _} =
      StoreConfig.upsert(t.id, "big", %{max_bytes: 9_000_000, max_entries: 5_000},
        authorize?: false,
        tenant: t.id
      )

    assert %{max_bytes: 2_000_000, max_entries: 100} = Limits.resolve(t.id, {:named, "big"})
  end

  test "a private cache store has no row: the tenant's values", %{tenant: t} do
    assert %{max_entries: max} = Limits.resolve(t.id, {:private, "p", "v1", "cache-1"})
    assert max == Defaults.store_max_entries()
  end
end
