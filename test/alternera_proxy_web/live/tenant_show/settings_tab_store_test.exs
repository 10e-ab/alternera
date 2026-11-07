defmodule AlterneraProxyWeb.TenantShow.SettingsTabStoreTest do
  @moduledoc """
  The Store and cache section of the Performance page edits the tenant's `store` settings group
  (spec 062): each field shows its default while empty, a save stores the
  numbers, and an emptied field stores nil, which reads as the default.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings.Defaults

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp performance_page(conn, tenant),
    do: live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=performance")

  @max_entries "#tenant-settings-form [data-setting='store_max_entries']"

  test "the card shows every field with its default and a help link",
       %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = performance_page(conn, tenant)

    assert has_element?(view, "#settings-card-store a[data-help-topic=settings_store]")
    assert has_element?(view, @max_entries, "default 10,000 entries")
    assert has_element?(view, "#tenant-settings-store-max-entries[value='']")

    for field <- ~w(store_default_ttl_seconds store_max_entries store_max_value_bytes
                    store_tenant_max_bytes store_tenant_max_entries cache_max_body_bytes
                    cache_spill_threshold_bytes cache_wait_ms) do
      assert has_element?(view, "#settings-card-store input[name='form[#{field}]']")
    end

    assert has_element?(
             view,
             "#tenant-settings-store-default-ttl-seconds[placeholder='300']"
           )

    assert has_element?(view, "#tenant-settings-cache-wait-ms[placeholder='5,000']")
  end

  test "saving stores the numbers", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = performance_page(conn, tenant)

    view
    |> form("#tenant-settings-form",
      form: %{
        "store_default_ttl_seconds" => "60",
        "store_max_entries" => "500",
        "store_max_value_bytes" => "2048",
        "cache_wait_ms" => "0"
      }
    )
    |> render_submit()

    stored = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert stored.store_default_ttl_seconds == 60
    assert stored.store_max_entries == 500
    assert stored.store_max_value_bytes == 2048
    assert stored.cache_wait_ms == 0
    assert stored.store_tenant_max_bytes == nil

    refute has_element?(view, "#settings-error-store")
    assert has_element?(view, "#tenant-settings-store-max-entries[value='500']")
  end

  test "an emptied field stores nil and shows the default again",
       %{conn: conn, tenant: tenant} do
    tenant
    |> Ash.Changeset.for_update(:update_store, %{store_max_entries: 42, cache_wait_ms: 100})
    |> Ash.update!(authorize?: false)

    {:ok, view, _html} = performance_page(conn, tenant)
    assert has_element?(view, "#tenant-settings-store-max-entries[value='42']")

    view
    |> form("#tenant-settings-form", form: %{"store_max_entries" => "", "cache_wait_ms" => "100"})
    |> render_submit()

    stored = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert stored.store_max_entries == nil
    assert stored.cache_wait_ms == 100

    assert has_element?(view, "#tenant-settings-store-max-entries[value='']")

    assert has_element?(
             view,
             "#tenant-settings-store-max-entries[placeholder='#{format(Defaults.store_max_entries())}']"
           )
  end

  test "a value outside the range is refused with the reason", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = performance_page(conn, tenant)

    view
    |> form("#tenant-settings-form", form: %{"store_max_value_bytes" => "10"})
    |> render_submit()

    assert has_element?(view, "#settings-error-store")
    assert has_element?(view, "#tenant-settings-store-max-value-bytes[value='10']")
    assert Ash.get!(Tenant, tenant.id, authorize?: false).store_max_value_bytes == nil
  end

  defp format(n), do: AlterneraProxyWeb.CoreComponents.format_integer(n)
end
