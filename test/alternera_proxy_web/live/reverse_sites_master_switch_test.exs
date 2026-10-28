defmodule AlterneraProxyWeb.ReverseSitesMasterSwitchTest do
  @moduledoc """
  The Reverse Proxy switch and the site cap on the Reverse Sites tab were read
  once when the tab mounted, so a change made on the Configuration tab or over
  the API showed only after a reload. The tab now follows the tenant the page
  holds, and its own toggle hands the page the fresh tenant so a later render
  does not put the old state back.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, view, _html} =
      live(log_in_user(conn, admin), "/tenants/#{tenant.id}?tenants_tab=reverse_sites")

    %{view: view, tenant: tenant, admin: admin}
  end

  test "a change reported by another tab shows without a remount", %{
    view: view,
    tenant: tenant,
    admin: admin
  } do
    assert render(view) =~ "Enable Reverse Proxy"
    assert render(view) =~ "of #{tenant.max_reverse_sites} sites"

    updated =
      tenant
      |> Ash.Changeset.for_update(
        :update_reverse_proxy,
        %{reverse_proxy_enabled: true, max_reverse_sites: 3},
        actor: admin
      )
      |> Ash.update!()

    send(view.pid, {:settings_tab_notify, {:tenant_updated, updated}})

    html = render(view)
    assert html =~ "Disable Reverse Proxy"
    assert html =~ "of 3 sites"
  end

  test "the tab's own toggle survives a later page render", %{view: view} do
    view
    |> element("#toggle-reverse-proxy")
    |> render_click()

    assert render(view) =~ "Disable Reverse Proxy"

    # Any parent assign change re-sends the page's tenant to the tab.
    send(view.pid, {:settings_tab_notify, {:interval_transition_updated, %{}}})

    assert render(view) =~ "Disable Reverse Proxy"
  end
end
