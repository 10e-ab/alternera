defmodule AlterneraProxyWeb.TenantShow.SettingsTabBodyCapMaximaTest do
  @moduledoc """
  The body matching cap and the body inspection cap have a maximum
  (`Settings.Defaults.body_match_max_bytes_ceiling/0`, 1 MiB, and
  `body_inspect_max_bytes_ceiling/0`, 2 MiB). The inputs on the Settings
  page advertise it, the help text names it, and a save above it shows the
  resource's error in the section and stores nothing.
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

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")
    view
  end

  defp save(view, params) do
    view
    |> form("#tenant-settings-form", %{"form" => params})
    |> render_submit()
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "the ceilings are 1 MiB for matching and 2 MiB for inspection" do
    assert Defaults.body_match_max_bytes_ceiling() == 1_048_576
    assert Defaults.body_inspect_max_bytes_ceiling() == 2_097_152
  end

  test "both inputs carry the attribute's maximum", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#tenant-settings-form input#tenant-settings-body-match-max-bytes" <>
               "[min='1'][max='#{Defaults.body_match_max_bytes_ceiling()}']"
           )

    assert has_element?(
             view,
             "#tenant-settings-form input#tenant-settings-body-inspect-max-bytes" <>
               "[min='0'][max='#{Defaults.body_inspect_max_bytes_ceiling()}']"
           )
  end

  test "the help text of each input names its maximum", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, "#tenant-settings-body-match-max-bytes-help", "1 MiB")
    assert has_element?(view, "#tenant-settings-body-inspect-max-bytes-help", "2 MiB")

    assert has_element?(
             view,
             "#tenant-settings-body-match-max-bytes-setting-more",
             "maximum 1,048,576"
           )

    assert has_element?(
             view,
             "#tenant-settings-body-inspect-max-bytes-setting-more",
             "maximum 2,097,152"
           )
  end

  test "a body inspection cap above the maximum shows the error and stores nothing", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    # A valid change rides along, to show the whole save is refused.
    save(view, %{"body_inspect_max_bytes" => "3000000", "body_match_max_bytes" => "4096"})

    assert has_element?(view, "#edit-proxy-form-error", "body_inspect_max_bytes")
    assert has_element?(view, "#edit-proxy-form-error", "2097152")
    assert has_element?(view, "#tenant-settings-body-inspect-max-bytes[value='3000000']")

    saved = stored(tenant)
    assert saved.body_inspect_max_bytes == 1_048_576
    assert saved.body_match_max_bytes == 65_536
  end

  test "a body matching cap above the maximum shows the error and stores nothing", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    save(view, %{"body_match_max_bytes" => "2000000"})

    assert has_element?(view, "#edit-proxy-form-error", "body_match_max_bytes")
    assert has_element?(view, "#edit-proxy-form-error", "1048576")
    assert stored(tenant).body_match_max_bytes == 65_536
  end

  test "the maximum itself is accepted", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    save(view, %{
      "body_inspect_max_bytes" => to_string(Defaults.body_inspect_max_bytes_ceiling()),
      "body_match_max_bytes" => to_string(Defaults.body_match_max_bytes_ceiling())
    })

    refute has_element?(view, "#edit-proxy-form-error")
    assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")

    saved = stored(tenant)
    assert saved.body_inspect_max_bytes == 2_097_152
    assert saved.body_match_max_bytes == 1_048_576
  end
end
