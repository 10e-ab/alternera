defmodule AlterneraProxyWeb.TenantShow.TokenEndpointUiTest do
  @moduledoc """
  The screens of the tenant's token endpoint: the Token scopes field of the
  proxy-user modals (`ProxyUser.token_scopes`), the "Token from this
  tenant's token endpoint" sign-in method of the site form, and the Token
  endpoint section of the Caller sign-in page (its URL and
  `Tenant.access_token_lifetime_s`). All under the `client_auth` licence.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSite

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp licence(client_auth?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, client_auth?) |> Map.put(:reverse_proxy, true)
    )
  end

  defp open(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view
  end

  defp tenant_proxy_users(tenant) do
    ProxyUser
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  describe "token scopes on a proxy user" do
    test "create stores the scopes, split on spaces and commas", %{conn: conn, tenant: tenant} do
      licence(true)
      view = open(conn, tenant, "proxy")
      view |> element("#new-proxy-user") |> render_click()

      assert has_element?(view, "#create_proxy_user_token_scopes")

      view
      |> form("form#create-proxy-user-form", %{
        "create_proxy_user_form" => %{
          "display_name" => "Orders client",
          "token_scopes" => "orders:read, orders:write orders:read"
        }
      })
      |> render_submit()

      assert [user] = tenant_proxy_users(tenant)
      assert user.token_scopes == ["orders:read", "orders:write"]
    end

    test "edit prefills and replaces them", %{conn: conn, tenant: tenant} do
      licence(true)
      user = create_proxy_user(tenant, %{token_scopes: ["a", "b"]})
      view = open(conn, tenant, "proxy")

      assert_eventually(fn -> assert has_element?(view, "#edit-proxy-user-#{user.id}") end)
      view |> element("#edit-proxy-user-#{user.id}") |> render_click()
      assert has_element?(view, "#edit_proxy_user_token_scopes[value='a b']")

      view
      |> form("form#edit-proxy-user-form", %{"edit_proxy_user_form" => %{"token_scopes" => "c"}})
      |> render_submit()

      assert Ash.get!(ProxyUser, user.id, tenant: tenant.id, authorize?: false).token_scopes ==
               ["c"]
    end

    test "unlicensed, the field is not shown", %{conn: conn, tenant: tenant} do
      licence(false)
      view = open(conn, tenant, "proxy")
      view |> element("#new-proxy-user") |> render_click()

      refute has_element?(view, "#create_proxy_user_token_scopes")
    end
  end

  describe "the site's sign-in method" do
    test "ticking it shows a note and saves the method", %{conn: conn, tenant: tenant} do
      licence(true)
      view = open(conn, tenant, "reverse_sites")
      view |> element("#new-reverse-site") |> render_click()
      view |> element("#reverse-site-sign-in-required") |> render_click()

      assert has_element?(view, "#reverse-site-sign-in-method-tenant_token:not([checked])")

      params = %{"sign_in_methods" => ["", "tenant_token"]}

      view
      |> form("form#reverse-site-form", %{"site_form" => params})
      |> render_change()

      assert has_element?(view, "#reverse-site-tenant-token-note", "Token endpoint")

      tag = System.unique_integer([:positive])

      view
      |> form("form#reverse-site-form", %{
        "site_form" =>
          Map.merge(params, %{
            "name" => "Token Site #{tag}",
            "hostnames" => "token-#{tag}.alternera-test.example",
            "upstream_scheme" => "http",
            "upstream_host" => "upstream.internal",
            "upstream_port" => "8080"
          })
      })
      |> render_submit()

      assert [%{sign_in: :required, sign_in_methods: [:tenant_token]}] =
               Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)
    end
  end

  describe "the Token endpoint section" do
    test "shows the URL and saves the lifetime", %{conn: conn, tenant: tenant} do
      licence(true)
      view = open(conn, tenant, "caller_sign_in")

      assert has_element?(view, "#token-endpoint-url-code", "/oauth/#{tenant.id}/token")
      assert has_element?(view, "#token-lifetime[value='600']")

      view
      |> form("#token-lifetime-form", %{"access_token_lifetime_s" => "900"})
      |> render_submit()

      assert Ash.get!(Tenant, tenant.id, authorize?: false).access_token_lifetime_s == 900
      assert has_element?(view, "#token-lifetime[value='900']")
    end

    test "refuses a lifetime out of range", %{conn: conn, tenant: tenant} do
      licence(true)
      view = open(conn, tenant, "caller_sign_in")

      view
      |> form("#token-lifetime-form", %{"access_token_lifetime_s" => "30"})
      |> render_submit()

      assert Ash.get!(Tenant, tenant.id, authorize?: false).access_token_lifetime_s == 600
      assert render(view) =~ "60"
    end

    test "unlicensed, shows the notice and a disabled field", %{conn: conn, tenant: tenant} do
      licence(false)
      view = open(conn, tenant, "caller_sign_in")

      assert has_element?(view, "#token-endpoint-unlicensed")
      assert has_element?(view, "#token-lifetime[disabled]")
    end
  end
end
