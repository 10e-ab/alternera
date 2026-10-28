defmodule AlterneraProxyWeb.TenantShow.SettingsTabBodyMatchingTest do
  @moduledoc """
  The body matching switch and its cap on the Proxy Settings card, next to
  the body inspection cap they are independent of.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @params %{
    "allowed_inbound_protocols" => ["http1", "https1"],
    "allowed_outbound_protocols" => ["http1", "https1"],
    "recording_mode" => "record_all",
    "retry_policy" => "safe",
    "enable_response_decompression" => "true",
    "body_inspect_max_bytes" => "1048576"
  }

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

    view
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "the form has the switch, unticked, and both caps with their defaults", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, "#edit-proxy-form input[name='form[body_matching_enabled]']")

    refute has_element?(
             view,
             "#edit-proxy-form input[name='form[body_matching_enabled]'][checked]"
           )

    assert has_element?(
             view,
             "#edit-proxy-form input[name='form[body_match_max_bytes]'][min='1'][value='65536']"
           )

    assert has_element?(
             view,
             "#edit-proxy-form input[name='form[body_inspect_max_bytes]'][value='1048576']"
           )

    assert has_element?(view, "#tenant-settings-body-matching-cost")
    assert has_element?(view, "a[data-help-topic=settings_body_matching]")
  end

  test "saving turns body matching on and stores the cap", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)
    component = with_target(view, "#settings-tab")

    params =
      Map.merge(@params, %{"body_matching_enabled" => "true", "body_match_max_bytes" => "4096"})

    render_submit(component, "save_section", %{"form" => params})

    saved = stored(tenant)
    assert saved.body_matching_enabled == true
    assert saved.body_match_max_bytes == 4096
    assert saved.body_inspect_max_bytes == 1_048_576
  end

  test "an unticked box saves as off", %{conn: conn, tenant: tenant} do
    tenant
    |> Ash.Changeset.for_update(:update, %{body_matching_enabled: true}, authorize?: false)
    |> Ash.update!(authorize?: false)

    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#edit-proxy-form input[name='form[body_matching_enabled]'][checked]"
           )

    # An unticked checkbox sends no key at all. The test client merges the
    # DOM's checked boxes back into a form-level event, so the event goes
    # straight to the component.
    component = with_target(view, "#settings-tab")
    render_submit(component, "save_section", %{"form" => @params})

    assert stored(tenant).body_matching_enabled == false
  end

  test "an emptied cap writes 65,536 back", %{conn: conn, tenant: tenant} do
    tenant
    |> Ash.Changeset.for_update(:update, %{body_match_max_bytes: 1024}, authorize?: false)
    |> Ash.update!(authorize?: false)

    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#edit-proxy-form input[name='form[body_match_max_bytes]'][value='1024']"
           )

    component = with_target(view, "#settings-tab")

    render_submit(component, "save_section", %{
      "form" => Map.put(@params, "body_match_max_bytes", "")
    })

    assert stored(tenant).body_match_max_bytes == 65_536
  end

  test "the read-only card shows the switch and both caps", %{conn: conn, tenant: tenant} do
    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert html =~ "Body matching cap"
    assert html =~ "Body inspection cap"
    assert html =~ "body conditions never match"
  end
end
