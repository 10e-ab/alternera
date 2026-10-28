defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabLapsedPinsTest do
  @moduledoc """
  A per-user compiled-version pin keeps applying on the data plane after
  licensing stops covering `:compiled_proxy_users`, and clearing one is never
  gated — but the tab hid every version selector, so the page could not clear
  it. A row that HOLDS a pin now keeps a reduced selector (tenant default, or
  the pinned value as a non-selectable option); rows without pins show nothing.

  Rows arrive from an async Task, so row assertions poll.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp put_features(features), do: Licensing.put_test_override(:features, features)

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=proxy"

  # Pinned while licensed: the write bypasses the policy the way a tenant that
  # WAS licensed would have passed it.
  defp pin!(user, tenant, attrs) do
    ProxyUser.update!(user, attrs, authorize?: false, tenant: tenant.id)
  end

  defp reload(user, tenant),
    do: Ash.get!(ProxyUser, user.id, tenant: tenant.id, authorize?: false)

  defp await_row(view, user) do
    assert_eventually(fn -> assert has_element?(view, "#edit-proxy-user-#{user.id}") end)
  end

  describe "unlicensed" do
    test "a pinned row keeps a selector that can only clear the pin", %{
      conn: conn,
      tenant: tenant
    } do
      pinned =
        tenant
        |> create_proxy_user()
        |> pin!(tenant, %{mock_version: 3, compiled_pipelines_version: 0})

      plain = create_proxy_user(tenant)
      put_features(%{compiled_proxy_users: false})

      {:ok, view, _html} = live(conn, tab_path(tenant))
      await_row(view, pinned)
      await_row(view, plain)

      assert has_element?(view, "#proxy-users-lapsed-pins-notice")
      assert has_element?(view, "#proxy-user-lapsed-pins-#{pinned.id}")
      refute has_element?(view, "#proxy-user-lapsed-pins-#{plain.id}")

      mock = "#proxy-user-lapsed-pin-mock-#{pinned.id}"
      assert has_element?(view, "#{mock} option[value='']")
      assert has_element?(view, "#{mock} option[value='3'][selected][disabled]", "v3 (pinned)")
      # Two options and no more: nothing else can be selected.
      refute has_element?(view, "#{mock} option:nth-child(3)")
      assert has_element?(view, "#{mock} input[name='user-id'][value='#{pinned.id}']")
      assert has_element?(view, "#{mock} input[name='type'][value='mock']")

      assert has_element?(
               view,
               "#proxy-user-lapsed-pin-pipeline-#{pinned.id} option[value='0'][selected][disabled]",
               "Interpreted (pinned)"
             )

      refute has_element?(view, "#proxy-user-lapsed-pin-spy-#{pinned.id}")

      # The pinned option is disabled, so the form must be told the new value.
      view |> form(mock, %{"version" => ""}) |> render_change()

      assert_eventually(fn ->
        refute has_element?(view, mock)
      end)

      reloaded = reload(pinned, tenant)
      assert reloaded.mock_version == nil
      assert reloaded.compiled_pipelines_version == 0

      # The pipeline pin is still held, so the row and the notice stay.
      assert has_element?(view, "#proxy-user-lapsed-pin-pipeline-#{pinned.id}")
      assert has_element?(view, "#proxy-users-lapsed-pins-notice")

      view
      |> form("#proxy-user-lapsed-pin-pipeline-#{pinned.id}", %{"version" => ""})
      |> render_change()

      assert_eventually(fn ->
        refute has_element?(view, "#proxy-user-lapsed-pins-#{pinned.id}")
        refute has_element?(view, "#proxy-users-lapsed-pins-notice")
      end)

      assert reload(pinned, tenant).compiled_pipelines_version == nil
    end

    test "rows without pins show no selector and no notice", %{conn: conn, tenant: tenant} do
      plain = create_proxy_user(tenant)
      put_features(%{compiled_proxy_users: false})

      {:ok, view, _html} = live(conn, tab_path(tenant))
      await_row(view, plain)

      refute has_element?(view, "#proxy-users-lapsed-pins-notice")
      refute has_element?(view, "#proxy-user-lapsed-pins-#{plain.id}")
      refute has_element?(view, "form[phx-change='update_user_version']")
    end

    test "pinning stays refused, also as a direct event", %{conn: conn, tenant: tenant} do
      pinned = tenant |> create_proxy_user() |> pin!(tenant, %{mock_version: 3})
      plain = create_proxy_user(tenant)
      put_features(%{compiled_proxy_users: false})

      {:ok, view, _html} = live(conn, tab_path(tenant))
      await_row(view, pinned)

      for {user, type, version} <- [
            {plain, "mock", "2"},
            {pinned, "mock", "7"},
            {pinned, "spy", "0"}
          ] do
        view
        |> with_target("#proxy-users-tab")
        |> render_change("update_user_version", %{
          "user-id" => user.id,
          "type" => type,
          "version" => version
        })
      end

      assert reload(plain, tenant).mock_version == nil
      assert reload(pinned, tenant).mock_version == 3
      assert reload(pinned, tenant).spy_version == nil
    end
  end

  describe "licensed" do
    test "a pinned row gets neither the reduced selector nor the notice", %{
      conn: conn,
      tenant: tenant
    } do
      pinned = tenant |> create_proxy_user() |> pin!(tenant, %{mock_version: 3})
      put_features(%{compiled_proxy_users: true})

      {:ok, view, _html} = live(conn, tab_path(tenant))
      await_row(view, pinned)

      refute has_element?(view, "#proxy-users-lapsed-pins-notice")
      refute has_element?(view, "#proxy-user-lapsed-pins-#{pinned.id}")
    end
  end
end
