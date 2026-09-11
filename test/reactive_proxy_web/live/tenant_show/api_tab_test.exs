defmodule ReactiveProxyWeb.TenantShow.ApiTabTest do
  @moduledoc """
  Pagination of the API & Integration tab's key list.

  The control used to be gated in the template on a hardcoded
  `total_count > 10`. It is now driven by the page count that
  `ReactiveProxyWeb.Live.Shared.Pagination` computes, so a table that exactly
  fills one page shows no control and one row more opens a second page.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "api-tab-admin-#{unique_id}@test.com",
        name: "Api Tab Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  # Names end in a marker so "key-1-1-x" is never a substring of "key-1-10-x".
  defp add_keys(admin, tenant, unique_id, count) do
    Enum.map(1..count, fn n ->
      name = "key-#{unique_id}-#{n}-x"
      create_api_key(admin, tenant, %{name: name})
      name
    end)
  end

  defp names_shown(html, names), do: Enum.filter(names, &String.contains?(html, &1))

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=api"

  describe "regenerate" do
    test "the replacement key keeps the old key's default tenant", %{
      conn: conn,
      tenant: tenant,
      admin: admin,
      unique_id: unique_id
    } do
      name = "regen-#{unique_id}-x"
      old_key = create_api_key(admin, tenant, %{name: name, default_tenant_id: tenant.id})
      assert old_key.default_tenant_id == tenant.id

      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, tab_path(tenant))

      view
      |> element(
        "button[phx-click='show_regenerate_modal'][phx-value-api-key-id='#{old_key.id}']"
      )
      |> render_click()

      view
      |> form("form[phx-submit='confirm_regenerate']", %{"expires_in_days" => "30"})
      |> render_submit()

      require Ash.Query

      [new_key] =
        ReactiveProxy.Accounts.ApiKey
        |> Ash.Query.filter(name == ^name)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert new_key.id != old_key.id
      assert new_key.default_tenant_id == tenant.id
      assert new_key.role == old_key.role
    end
  end

  describe "api key list pagination" do
    test "a table that exactly fills one page renders no pagination control", %{
      conn: conn,
      tenant: tenant,
      admin: admin,
      unique_id: unique_id
    } do
      names = add_keys(admin, tenant, unique_id, 10)

      conn = log_in_user(conn, admin)
      {:ok, view, html} = live(conn, tab_path(tenant))

      assert length(names_shown(html, names)) == 10
      refute has_element?(view, "button[phx-click='api_keys_page']")
    end

    test "one row past a full page opens a second page holding it", %{
      conn: conn,
      tenant: tenant,
      admin: admin,
      unique_id: unique_id
    } do
      names = add_keys(admin, tenant, unique_id, 11)

      conn = log_in_user(conn, admin)
      {:ok, view, html} = live(conn, tab_path(tenant))

      first_page = names_shown(html, names)
      assert length(first_page) == 10

      assert has_element?(view, "button[phx-click='api_keys_page'][phx-value-page='2']")

      second_page =
        view
        |> element("button[phx-click='api_keys_page'][phx-value-page='2']")
        |> render_click()
        |> names_shown(names)

      # The one key the first page could not hold, and no other.
      assert length(second_page) == 1
      assert MapSet.new(first_page ++ second_page) == MapSet.new(names)
    end
  end
end
