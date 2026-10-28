defmodule AlterneraProxyWeb.TenantShow.SettingsTabStoreTest do
  @moduledoc """
  The Store and cache card edits the tenant's `store` settings group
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

  defp open_card(view) do
    view
    |> element("button[phx-click='edit_section'][phx-value-section='store']")
    |> render_click()
  end

  test "the card shows every field with its default and a help link",
       %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(view, "#settings-card-store a[data-help-topic=settings_store]")

    assert has_element?(
             view,
             "#tenant-settings-store-max-entries-value",
             "10,000 entries (default)"
           )

    open_card(view)

    assert has_element?(view, "#edit-store-form")

    for field <- ~w(store_default_ttl_seconds store_max_entries store_max_value_bytes
                    store_tenant_max_bytes store_tenant_max_entries cache_max_body_bytes
                    cache_spill_threshold_bytes cache_wait_ms) do
      assert has_element?(view, "#edit-store-form input[name='form[#{field}]']")
    end

    assert has_element?(
             view,
             "#tenant-settings-store-default-ttl-seconds[placeholder='300 (default)']"
           )

    assert has_element?(view, "#tenant-settings-cache-wait-ms[placeholder='5,000 (default)']")
  end

  test "saving stores the numbers", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    open_card(view)

    view
    |> form("#edit-store-form",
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

    refute has_element?(view, "#edit-store-form")
    assert has_element?(view, "#tenant-settings-store-max-entries-value", "500 entries")
  end

  test "an emptied field stores nil and shows the default again",
       %{conn: conn, tenant: tenant} do
    tenant
    |> Ash.Changeset.for_update(:update_store, %{store_max_entries: 42, cache_wait_ms: 100})
    |> Ash.update!(authorize?: false)

    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    assert has_element?(view, "#tenant-settings-store-max-entries-value", "42 entries")

    open_card(view)
    assert has_element?(view, "#tenant-settings-store-max-entries[value='42']")

    view
    |> form("#edit-store-form", form: %{"store_max_entries" => "", "cache_wait_ms" => "100"})
    |> render_submit()

    stored = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert stored.store_max_entries == nil
    assert stored.cache_wait_ms == 100

    assert has_element?(
             view,
             "#tenant-settings-store-max-entries-value",
             "#{format(Defaults.store_max_entries())} entries (default)"
           )
  end

  test "a value outside the range is refused with the reason", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    open_card(view)

    view
    |> form("#edit-store-form", form: %{"store_max_value_bytes" => "10"})
    |> render_submit()

    assert has_element?(view, "#edit-store-form")
    assert Ash.get!(Tenant, tenant.id, authorize?: false).store_max_value_bytes == nil
  end

  defp format(n), do: AlterneraProxyWeb.CoreComponents.format_integer(n)
end
