defmodule AlterneraProxyWeb.TenantSystemSettingsLinkTest do
  @moduledoc """
  The tenant page's "System settings" link (C6): without
  `:super_admin_bypass` the top bar's Admin link leads to the tenant page, so
  a super admin reaches the System tab from there. Shown on the rule
  `AdminLive.system_only_offered?/1` admits by, which needs `:multi_user`:
  without it the assistant's installation card is on the tenant page.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing

  @link "#tenant-system-settings-link"

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  defp tenant_path(tenant), do: ~p"/tenants/#{tenant.id}"

  defp super_admin(conn, tenant) do
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    log_in_user(conn, user)
  end

  test "a super admin without the bypass sees the link, and it leads to the System tab",
       %{conn: conn, tenant: tenant} do
    features(%{super_admin_bypass: false, multi_user: true, assistant: true})
    conn = super_admin(conn, tenant)

    {:ok, view, _html} = live(conn, tenant_path(tenant))
    assert has_element?(view, @link)

    {:ok, admin_view, _html} =
      view
      |> element(@link)
      |> render_click()
      |> follow_redirect(conn, "/admin?admin_tab=assistant")

    assert has_element?(admin_view, "#system-assistant-card")
  end

  test "a single-user install has no link", %{conn: conn, tenant: tenant} do
    features(%{super_admin_bypass: false, multi_user: false, assistant: true})

    {:ok, view, _html} = live(super_admin(conn, tenant), tenant_path(tenant))

    refute has_element?(view, @link)
  end

  test "without the assistant gate the link is absent", %{conn: conn, tenant: tenant} do
    features(%{super_admin_bypass: false, multi_user: false, assistant: false})

    {:ok, view, _html} = live(super_admin(conn, tenant), tenant_path(tenant))

    refute has_element?(view, @link)
  end

  test "a super admin with the bypass does not get it", %{conn: conn, tenant: tenant} do
    features(%{super_admin_bypass: true, multi_user: true, assistant: true})

    {:ok, view, _html} = live(super_admin(conn, tenant), tenant_path(tenant))

    refute has_element?(view, @link)
  end

  test "a tenant admin who is not a super admin does not get it", %{conn: conn, tenant: tenant} do
    features(%{super_admin_bypass: false, multi_user: false, assistant: true})
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, view, _html} = live(log_in_user(conn, user), tenant_path(tenant))

    refute has_element?(view, @link)
  end
end
