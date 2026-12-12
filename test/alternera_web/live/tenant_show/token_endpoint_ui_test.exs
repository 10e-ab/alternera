defmodule AlterneraWeb.TenantShow.TokenEndpointUiTest do
  @moduledoc """
  The screens of the tenant's token endpoint: the Token scopes field of the
  client modals (`Client.token_scopes`), the "Token from this
  tenant's token endpoint" sign-in method of the site form, and the Token
  endpoint section of the Client sign-in page (its URL and
  `Tenant.access_token_lifetime_s`).
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.Accounts.Tenant
  alias Alternera.Proxy.ReverseSite

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp open(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view
  end

  defp tenant_clients(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  describe "token scopes on a client" do
    test "create stores the scopes, split on spaces and commas", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant, "clients")
      view |> element("#new-client") |> render_click()

      assert has_element?(view, "#create_client_token_scopes")

      view
      |> form("form#create-client-form", %{
        "create_client_form" => %{
          "display_name" => "Orders client",
          "token_scopes" => "orders:read, orders:write orders:read"
        }
      })
      |> render_submit()

      assert [user] = tenant_clients(tenant)
      assert user.token_scopes == ["orders:read", "orders:write"]
    end

    test "edit prefills and replaces them", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{token_scopes: ["a", "b"]})
      view = open(conn, tenant, "clients")

      assert_eventually(fn -> assert has_element?(view, "#edit-client-#{user.id}") end)
      view |> element("#edit-client-#{user.id}") |> render_click()
      assert has_element?(view, "#edit_client_token_scopes[value='a b']")

      view
      |> form("form#edit-client-form", %{"edit_client_form" => %{"token_scopes" => "c"}})
      |> render_submit()

      assert Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false).token_scopes ==
               ["c"]
    end
  end

  describe "the site's sign-in method" do
    test "ticking it shows a note and saves the method", %{conn: conn, tenant: tenant} do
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
      view = open(conn, tenant, "tokens")

      assert has_element?(view, "#token-endpoint-url-code", "/oauth/#{tenant.id}/token")
      assert has_element?(view, "#token-lifetime[value='600']")

      view
      |> form("#token-lifetime-form", %{"access_token_lifetime_s" => "900"})
      |> render_submit()

      assert Ash.get!(Tenant, tenant.id, authorize?: false).access_token_lifetime_s == 900
      assert has_element?(view, "#token-lifetime[value='900']")
    end

    test "refuses a lifetime out of range", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant, "tokens")

      view
      |> form("#token-lifetime-form", %{"access_token_lifetime_s" => "30"})
      |> render_submit()

      assert Ash.get!(Tenant, tenant.id, authorize?: false).access_token_lifetime_s == 600
      assert render(view) =~ "60"
    end
  end
end
