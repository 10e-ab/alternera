defmodule AlterneraWeb.TenantShow.ReverseSitesTabSignInMethodsTest do
  @moduledoc """
  The "How clients sign in" part of the reverse site form
  (`sign_in_methods`, `trusted_issuer_ids`): a checkbox per method once
  Sign-in is Optional or Required, the key header only with API key ticked,
  the tenant's trusted issuers with the token method, and a note with
  Client certificate.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.Proxy.ReverseSite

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
          audiences: ["orders-api"]
        },
        attrs
      ),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_site(tenant, attrs) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "Methods Site #{tag}",
      hostnames: ["methods-#{tag}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
    view
  end

  defp open_new_site_form(conn, tenant) do
    open_workbench(conn, "reverse-site:#{tenant.id}:new")
  end

  defp open_edit_form(conn, tenant, site) do
    open_workbench(conn, "reverse-site:#{tenant.id}:#{site.id}")
  end

  defp new_site_params(overrides) do
    tag = System.unique_integer([:positive])

    Map.merge(
      %{
        "name" => "Form Site #{tag}",
        "hostnames" => "form-#{tag}.alternera-test.example",
        "upstream_scheme" => "http",
        "upstream_host" => "upstream.internal",
        "upstream_port" => "8080"
      },
      overrides
    )
  end

  defp pick_mode(view, mode),
    do: view |> element("#p0-reverse-site-sign-in-#{mode}") |> render_click()

  defp change(view, params) do
    view
    |> form("form#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()
  end

  defp submit(view, params) do
    view
    |> form("form#p0-reverse-site-form", %{"site_form" => params})
    |> render_change()

    view |> element("form#p0-reverse-site-form") |> render_submit()
  end

  defp stored_sites(tenant), do: Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  describe "sign-in methods" do
    test "the methods show off Open, API key ticked by default", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      refute has_element?(view, "#p0-reverse-site-sign-in-methods")

      pick_mode(view, :optional)

      assert has_element?(view, "#p0-reverse-site-sign-in-method-api_key[checked]")
      assert has_element?(view, "#p0-reverse-site-sign-in-method-jwt:not([checked])")

      assert has_element?(
               view,
               "#p0-reverse-site-sign-in-method-client_certificate:not([checked])"
             )

      assert has_element?(view, "input#p0-reverse-site-api-key-header")
      refute has_element?(view, "#p0-reverse-site-trusted-issuers")
      refute has_element?(view, "#p0-reverse-site-client-certificate-note")
    end

    test "unticking API key hides the key header", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)

      change(view, %{"sign_in_methods" => ["", "client_certificate"]})

      refute has_element?(view, "input#p0-reverse-site-api-key-header")
      assert has_element?(view, "#p0-reverse-site-client-certificate-note", "plain HTTP")
    end

    test "the token method lists the tenant's issuers and saves the ticked ones", %{
      conn: conn,
      tenant: tenant
    } do
      chosen = create_issuer(tenant, %{name: "Company sign-in"})
      other = create_issuer(tenant)
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)

      change(view, %{"sign_in_methods" => ["", "api_key", "jwt"]})

      assert has_element?(view, "#p0-reverse-site-trusted-issuers", "Company sign-in")
      assert has_element?(view, "#p0-reverse-site-trusted-issuers", chosen.issuer)
      assert has_element?(view, "#p0-reverse-site-trusted-issuer-#{other.id}")

      submit(
        view,
        new_site_params(%{
          "sign_in_methods" => ["", "api_key", "jwt"],
          "trusted_issuer_ids" => ["", chosen.id]
        })
      )

      refute has_element?(view, "#p0-reverse-site-error")

      assert [%{sign_in: :required, sign_in_methods: [:api_key, :jwt], trusted_issuer_ids: ids}] =
               stored_sites(tenant)

      assert ids == [chosen.id]
    end

    test "with no issuers the token method points to the page they are added on", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :optional)
      change(view, %{"sign_in_methods" => ["", "jwt"]})

      assert has_element?(view, "#p0-reverse-site-no-trusted-issuers", "trusts no issuer yet")
    end

    test "the token method without an issuer is refused", %{conn: conn, tenant: tenant} do
      create_issuer(tenant)
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :optional)

      submit(view, new_site_params(%{"sign_in_methods" => ["", "jwt"]}))

      assert has_element?(view, "#p0-reverse-site-error", "trusted issuer")
      assert stored_sites(tenant) == []
    end

    test "no method ticked is refused", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)

      submit(view, new_site_params(%{"sign_in_methods" => [""]}))

      assert has_element?(view, "#p0-reverse-site-error", "at least one way")
      assert stored_sites(tenant) == []
    end

    test "an edit shows the stored methods and issuers", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)

      site =
        create_site(tenant, %{
          sign_in: :required,
          sign_in_methods: [:jwt, :client_certificate],
          trusted_issuer_ids: [issuer.id]
        })

      view = open_edit_form(conn, tenant, site)

      assert has_element?(view, "#p0-reverse-site-sign-in-method-jwt[checked]")
      assert has_element?(view, "#p0-reverse-site-sign-in-method-api_key:not([checked])")
      assert has_element?(view, "#p0-reverse-site-trusted-issuer-#{issuer.id}[checked]")
      refute has_element?(view, "input#p0-reverse-site-api-key-header")

      submit(view, %{"sign_in_methods" => ["", "client_certificate"]})

      assert %{sign_in_methods: [:client_certificate], trusted_issuer_ids: [_]} =
               stored(tenant, site)
    end

    test "going to Open keeps the methods", %{conn: conn, tenant: tenant} do
      site = create_site(tenant, %{sign_in: :optional, sign_in_methods: [:client_certificate]})
      view = open_edit_form(conn, tenant, site)
      pick_mode(view, :open)

      refute has_element?(view, "#p0-reverse-site-sign-in-methods")
      submit(view, %{})

      assert %{sign_in: :open, sign_in_methods: [:client_certificate]} = stored(tenant, site)
    end

    test "the list badge names the methods", %{conn: conn, tenant: tenant} do
      site = create_site(tenant, %{sign_in: :required, sign_in_methods: [:api_key, :jwt]})
      view = open_tab(conn, tenant)

      assert has_element?(
               view,
               "#site-sign-in-#{site.id}[title*='API key, Token from a trusted issuer (JWT or introspection)']"
             )
    end
  end
end
