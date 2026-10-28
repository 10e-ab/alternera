defmodule AlterneraProxyWeb.TenantShow.AuthorizationPrefixTest do
  @moduledoc """
  A blank Authorization Header Prefix used to be saved as `Bearer`; it is now
  saved as the empty string, which sends the bare token.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query
  alias AlterneraProxy.Testing.AuthProfile

  test "a blank prefix is stored empty and the default stays Bearer", %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "prefix-admin-#{unique_id}@test.com",
        name: "Prefix Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

    view |> element("button[phx-click='show_create_profile_modal']") |> render_click()
    assert has_element?(view, "input[name='profile_form[header_prefix]'][value='Bearer']")

    view
    |> form("form[phx-submit='save_profile']", %{
      "profile_form" => %{"grant_type" => "static_token"}
    })
    |> render_change()

    view
    |> form("form[phx-submit='save_profile']", %{
      "profile_form" => %{
        "name" => "Bare token #{unique_id}",
        "host_pattern" => "bare-#{unique_id}.example.com",
        "grant_type" => "static_token",
        "static_token" => "tok",
        "header_prefix" => "",
        "enabled" => "true"
      }
    })
    |> render_submit()

    assert %AuthProfile{header_prefix: ""} =
             AuthProfile
             |> Ash.Query.filter(host_pattern == ^"bare-#{unique_id}.example.com")
             |> Ash.read_one!(tenant: tenant.id, authorize?: false)
  end
end
