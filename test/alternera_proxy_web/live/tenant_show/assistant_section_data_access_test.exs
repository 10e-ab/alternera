defmodule AlterneraProxyWeb.TenantShow.AssistantSectionDataAccessTest do
  @moduledoc """
  What the in-app assistant may read of the tenant's recorded traffic
  (`Tenant.assistant_data_access`, spec 057, D1), set on the tenant's
  Assistant card (the Assistant tab's Settings sub-tab) rather than the
  Data Masking card. Not gated by licensing;
  shown read-only and saved with the card.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  @select "select#tenant-assistant-data-access"
  @form "#tenant-assistant-form"

  setup %{conn: conn} do
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp open_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=assistant")
    view |> element("#tenant-assistant-edit") |> render_click()
    view
  end

  test "the card shows the default level, and the masking card no longer does", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=assistant")

    assert has_element?(view, "#tenant-assistant-data-access-value", "Configuration only")
    refute has_element?(view, "#tenant-settings-assistant-data-access-value")
  end

  test "the form offers the three levels with the stored one selected", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_form(conn, tenant)

    assert has_element?(
             view,
             @select <> " option[value='config_only'][selected]",
             "Configuration only"
           )

    assert has_element?(view, @select <> " option[value='masked']", "Traffic, masked")
    assert has_element?(view, @select <> " option[value='unmasked']", "Traffic, unmasked")
  end

  test "saving the card stores the level and shows it", %{conn: conn, tenant: tenant} do
    view = open_form(conn, tenant)

    view
    |> form(@form, %{"tenant_assistant" => %{"assistant_data_access" => "masked"}})
    |> render_submit()

    refute has_element?(view, @form)
    assert reload(tenant).assistant_data_access == :masked
    assert has_element?(view, "#tenant-assistant-data-access-value", "Traffic, masked")
  end

  test "an unknown level is not stored", %{conn: conn, tenant: tenant} do
    view = open_form(conn, tenant)

    view
    |> element(@form)
    |> render_submit(%{"tenant_assistant" => %{"assistant_data_access" => "everything"}})

    assert has_element?(view, @form)
    assert reload(tenant).assistant_data_access == :config_only
  end
end
