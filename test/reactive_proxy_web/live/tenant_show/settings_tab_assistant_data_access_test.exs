defmodule ReactiveProxyWeb.TenantShow.SettingsTabAssistantDataAccessTest do
  @moduledoc """
  "Assistant data access" on the Data Masking card (spec 057, D1): what the
  in-app assistant may read of the tenant's recorded traffic. Not gated by
  licensing; shown read-only and saved with the masking section.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant

  @select "select#tenant-settings-assistant-data-access"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp edit_masking(view) do
    view
    |> element("[phx-click='edit_section'][phx-value-section='masking']")
    |> render_click()
  end

  test "the card shows the default level", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-assistant-data-access-value",
             "Configuration only"
           )
  end

  test "the form offers the three levels with the stored one selected", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    edit_masking(view)

    assert has_element?(
             view,
             @select <> " option[value='config_only'][selected]",
             "Configuration only"
           )

    assert has_element?(view, @select <> " option[value='masked']", "Traffic, masked")
    assert has_element?(view, @select <> " option[value='unmasked']", "Traffic, unmasked")
  end

  test "saving the section stores the level and the card shows it", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    edit_masking(view)

    view
    |> form("#edit-masking-form", %{"form" => %{"assistant_data_access" => "masked"}})
    |> render_submit()

    refute has_element?(view, "#edit-masking-form")
    assert reload(tenant).assistant_data_access == :masked
    assert has_element?(view, "#tenant-settings-assistant-data-access-value", "Traffic, masked")
  end

  test "an unknown level is not stored", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
    edit_masking(view)

    view
    |> with_target("#settings-tab")
    |> render_submit("save_section", %{
      "form" => %{
        "mask_headers" => "",
        "mask_query_params" => "",
        "mask_body_patterns" => "",
        "assistant_data_access" => "everything"
      }
    })

    assert reload(tenant).assistant_data_access == :config_only
  end
end
