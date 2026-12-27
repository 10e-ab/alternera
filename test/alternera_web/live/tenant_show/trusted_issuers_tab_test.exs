defmodule AlterneraWeb.TenantShow.TrustedIssuersTabTest do
  @moduledoc """
  The Trusted issuers section of the Reverse Sites tab
  (`TenantShow.TrustedIssuersTab`): list, create, edit, turn off and on,
  delete.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.Testing.AuthProfile

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp create_issuer(tenant, attrs \\ %{}) do
    tag = System.unique_integer([:positive])

    TrustedIssuer
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Issuer #{tag}",
          issuer: "https://login-#{tag}.example.com/",
          jwks_url: "https://login-#{tag}.example.com/jwks.json",
          audiences: ["orders-api", "billing-api"]
        },
        attrs
      ),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_client_credentials_profile(tenant) do
    tag = System.unique_integer([:positive])

    AuthProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Introspection client #{tag}",
        host_pattern: "api-#{tag}.example.com",
        grant_type: :oauth2_client_credentials,
        token_url: "https://login.example.com/oauth2/token",
        client_id: "proxy-#{tag}",
        client_secret: "secret"
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=tokens")
    view
  end

  defp submit(view, params) do
    view
    |> form("form#trusted-issuer-form", %{"issuer_form" => params})
    |> render_submit()
  end

  defp stored_issuers(tenant), do: Ash.read!(TrustedIssuer, tenant: tenant.id, authorize?: false)

  defp stored(tenant, issuer),
    do: Ash.get!(TrustedIssuer, issuer.id, tenant: tenant.id, authorize?: false)

  describe "trusted issuers" do
    test "the list shows an issuer's name, issuer, audiences and state", %{
      conn: conn,
      tenant: tenant
    } do
      issuer = create_issuer(tenant, %{name: "Company sign-in"})
      off = create_issuer(tenant, %{active: false})
      view = open_tab(conn, tenant)

      assert has_element?(view, "#trusted-issuers-list", "Company sign-in")
      assert has_element?(view, "#trusted-issuers-list", issuer.issuer)
      assert has_element?(view, "#trusted-issuers-list", "orders-api, billing-api")
      assert has_element?(view, "#trusted-issuer-state-#{issuer.id}", "Active")
      assert has_element?(view, "#trusted-issuer-state-#{off.id}", "Off")
    end

    test "a new issuer is created from the form", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      view |> element("#new-trusted-issuer") |> render_click()

      submit(view, %{
        "name" => "Company sign-in",
        "issuer" => "https://login.example.com/",
        "jwks_url" => "https://login.example.com/jwks.json",
        "audiences" => " orders-api, billing-api,, ",
        "subject_claim" => "client_id",
        "scope_claim" => "scp",
        "groups_claim" => "",
        "accept_unmapped_subjects" => "true"
      })

      refute has_element?(view, "form#trusted-issuer-form")

      assert [
               %{
                 name: "Company sign-in",
                 issuer: "https://login.example.com/",
                 audiences: ["orders-api", "billing-api"],
                 subject_claim: "client_id",
                 scope_claim: "scp",
                 groups_claim: nil,
                 accept_unmapped_subjects: true,
                 active: true
               }
             ] = stored_issuers(tenant)

      assert has_element?(view, "#trusted-issuers-list", "Company sign-in")
    end

    test "a key set URL over http is refused with the resource's message", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      view |> element("#new-trusted-issuer") |> render_click()

      submit(view, %{
        "name" => "Plain",
        "issuer" => "https://login.example.com/",
        "jwks_url" => "http://login.example.com/jwks.json",
        "audiences" => "orders-api"
      })

      assert has_element?(view, "#trusted-issuer-form-error", "https://")
      assert stored_issuers(tenant) == []
    end

    test "an edit changes the trust fields", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_tab(conn, tenant)
      view |> element("#edit-trusted-issuer-#{issuer.id}") |> render_click()

      assert has_element?(view, "#trusted-issuer-audiences[value='orders-api, billing-api']")

      submit(view, %{"audiences" => "orders-api", "groups_claim" => "roles"})

      assert %{audiences: ["orders-api"], groups_claim: "roles"} = stored(tenant, issuer)
    end

    test "an issuer is turned off and on", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_tab(conn, tenant)

      view |> element("#toggle-trusted-issuer-#{issuer.id}") |> render_click()
      assert has_element?(view, "#trusted-issuer-state-#{issuer.id}", "Off")
      refute stored(tenant, issuer).active

      view |> element("#toggle-trusted-issuer-#{issuer.id}") |> render_click()
      assert has_element?(view, "#trusted-issuer-state-#{issuer.id}", "Active")
    end

    test "an issuer is deleted after a confirm", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_tab(conn, tenant)

      assert has_element?(view, "#delete-trusted-issuer-#{issuer.id}[data-confirm]")
      view |> element("#delete-trusted-issuer-#{issuer.id}") |> render_click()

      refute has_element?(view, "#trusted-issuer-state-#{issuer.id}")
      assert stored_issuers(tenant) == []
    end

    test "a new issuer shows in the site form", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      view |> element("#new-trusted-issuer") |> render_click()

      submit(view, %{
        "name" => "Fresh",
        "issuer" => "https://fresh.example.com/",
        "jwks_url" => "https://fresh.example.com/jwks.json",
        "audiences" => "orders-api"
      })

      [issuer] = stored_issuers(tenant)

      site = open_workbench(conn, "reverse-site:#{tenant.id}:new")
      site |> element("#p0-reverse-site-sign-in-optional") |> render_click()

      site
      |> form("form#p0-reverse-site-form", %{"site_form" => %{"sign_in_methods" => ["", "jwt"]}})
      |> render_change()

      assert has_element?(site, "#p0-reverse-site-trusted-issuer-#{issuer.id}")
    end

    test "an introspection issuer is created from the form", %{conn: conn, tenant: tenant} do
      profile = create_client_credentials_profile(tenant)
      view = open_tab(conn, tenant)
      view |> element("#new-trusted-issuer") |> render_click()

      assert has_element?(view, "#trusted-issuer-kind-jwt[aria-checked='true']")
      assert has_element?(view, "#trusted-issuer-jwks-url")
      refute has_element?(view, "#trusted-issuer-introspection-url")

      view |> element("#trusted-issuer-kind-introspection") |> render_click()

      assert has_element?(view, "#trusted-issuer-kind-introspection[aria-checked='true']")
      refute has_element?(view, "#trusted-issuer-jwks-url")
      assert has_element?(view, "#trusted-issuer-introspection-cache[value='30']")

      assert has_element?(
               view,
               "#trusted-issuer-introspection-auth-profile option[value='#{profile.id}']"
             )

      submit(view, %{
        "name" => "Opaque tokens",
        "issuer" => "https://login.example.com/",
        "introspection_url" => "https://login.example.com/oauth2/introspect",
        "introspection_auth_profile_id" => profile.id,
        "introspection_cache_s" => "10",
        "audiences" => "orders-api"
      })

      refute has_element?(view, "form#trusted-issuer-form")

      assert [
               %{
                 kind: :introspection,
                 jwks_url: nil,
                 introspection_url: "https://login.example.com/oauth2/introspect",
                 introspection_cache_s: 10
               } = issuer
             ] = stored_issuers(tenant)

      assert issuer.introspection_auth_profile_id == profile.id
      assert has_element?(view, "#trusted-issuer-kind-#{issuer.id}", "Introspection")

      assert has_element?(
               view,
               "#trusted-issuer-url-#{issuer.id}",
               "https://login.example.com/oauth2/introspect"
             )
    end

    test "an introspection issuer without an auth profile is refused", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      view |> element("#new-trusted-issuer") |> render_click()
      view |> element("#trusted-issuer-kind-introspection") |> render_click()

      submit(view, %{
        "name" => "Opaque tokens",
        "issuer" => "https://login.example.com/",
        "introspection_url" => "https://login.example.com/oauth2/introspect",
        "audiences" => "orders-api"
      })

      assert has_element?(view, "#trusted-issuer-form-error", "auth profile")
      assert stored_issuers(tenant) == []
    end
  end
end
