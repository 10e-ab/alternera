defmodule AlterneraProxyWeb.TenantShow.ReverseSitesTabSignInMethodsTest do
  @moduledoc """
  The "How callers sign in" part of the reverse site form
  (`sign_in_methods`, `trusted_issuer_ids`): a checkbox per method once
  Sign-in is Optional or Required, the key header only with API key ticked,
  the tenant's trusted issuers with the token method, and a note with
  Client certificate. All under the `client_auth` licence; without it the
  stored methods show read-only and a save keeps them.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.TrustedIssuer
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSite

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    set_client_auth(true)
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp set_client_auth(enabled?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, enabled?) |> Map.put(:reverse_proxy, true)
    )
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
    view = open_tab(conn, tenant)
    view |> element("#new-reverse-site") |> render_click()
    view
  end

  defp open_edit_form(conn, tenant, site) do
    view = open_tab(conn, tenant)
    view |> element("#edit-site-#{site.id}") |> render_click()
    view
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
    do: view |> element("#reverse-site-sign-in-#{mode}") |> render_click()

  defp change(view, params) do
    view
    |> form("form#reverse-site-form", %{"site_form" => params})
    |> render_change()
  end

  defp submit(view, params) do
    view
    |> form("form#reverse-site-form", %{"site_form" => params})
    |> render_submit()
  end

  defp stored_sites(tenant), do: Ash.read!(ReverseSite, tenant: tenant.id, authorize?: false)

  defp stored(tenant, site),
    do: Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)

  describe "with the client_auth licence" do
    test "the methods show off Open, API key ticked by default", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      refute has_element?(view, "#reverse-site-sign-in-methods")

      pick_mode(view, :optional)

      assert has_element?(view, "#reverse-site-sign-in-method-api_key[checked]")
      assert has_element?(view, "#reverse-site-sign-in-method-jwt:not([checked])")
      assert has_element?(view, "#reverse-site-sign-in-method-client_certificate:not([checked])")
      assert has_element?(view, "input#reverse-site-api-key-header")
      refute has_element?(view, "#reverse-site-trusted-issuers")
      refute has_element?(view, "#reverse-site-client-certificate-note")
    end

    test "unticking API key hides the key header", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)

      change(view, %{"sign_in_methods" => ["", "client_certificate"]})

      refute has_element?(view, "input#reverse-site-api-key-header")
      assert has_element?(view, "#reverse-site-client-certificate-note", "plain HTTP")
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

      assert has_element?(view, "#reverse-site-trusted-issuers", "Company sign-in")
      assert has_element?(view, "#reverse-site-trusted-issuers", chosen.issuer)
      assert has_element?(view, "#reverse-site-trusted-issuer-#{other.id}")

      submit(
        view,
        new_site_params(%{
          "sign_in_methods" => ["", "api_key", "jwt"],
          "trusted_issuer_ids" => ["", chosen.id]
        })
      )

      refute has_element?(view, "form#reverse-site-form")

      assert [%{sign_in: :required, sign_in_methods: [:api_key, :jwt], trusted_issuer_ids: ids}] =
               stored_sites(tenant)

      assert ids == [chosen.id]
    end

    test "with no issuers the token method points to the section below", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :optional)
      change(view, %{"sign_in_methods" => ["", "jwt"]})

      assert has_element?(view, "#reverse-site-no-trusted-issuers", "Trusted issuers section")
    end

    test "the token method without an issuer is refused", %{conn: conn, tenant: tenant} do
      create_issuer(tenant)
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :optional)

      submit(view, new_site_params(%{"sign_in_methods" => ["", "jwt"]}))

      assert has_element?(view, "#reverse-site-form-error", "trusted issuer")
      assert stored_sites(tenant) == []
    end

    test "no method ticked is refused", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)

      submit(view, new_site_params(%{"sign_in_methods" => [""]}))

      assert has_element?(view, "#reverse-site-form-error", "at least one way")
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

      assert has_element?(view, "#reverse-site-sign-in-method-jwt[checked]")
      assert has_element?(view, "#reverse-site-sign-in-method-api_key:not([checked])")
      assert has_element?(view, "#reverse-site-trusted-issuer-#{issuer.id}[checked]")
      refute has_element?(view, "input#reverse-site-api-key-header")

      submit(view, %{"sign_in_methods" => ["", "client_certificate"]})

      assert %{sign_in_methods: [:client_certificate], trusted_issuer_ids: [_]} =
               stored(tenant, site)
    end

    test "going to Open keeps the methods", %{conn: conn, tenant: tenant} do
      site = create_site(tenant, %{sign_in: :optional, sign_in_methods: [:client_certificate]})
      view = open_edit_form(conn, tenant, site)
      pick_mode(view, :open)

      refute has_element?(view, "#reverse-site-sign-in-methods")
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

  describe "without the client_auth licence" do
    setup do
      set_client_auth(false)
      :ok
    end

    test "the stored methods show read-only and an edit keeps them", %{
      conn: conn,
      tenant: tenant
    } do
      issuer = create_issuer(tenant)

      site =
        create_site(tenant, %{
          sign_in: :required,
          sign_in_methods: [:jwt],
          trusted_issuer_ids: [issuer.id]
        })

      view = open_edit_form(conn, tenant, site)

      refute has_element?(view, "#reverse-site-sign-in-methods")

      assert has_element?(
               view,
               "#reverse-site-sign-in-unlicensed-methods",
               "Token from a trusted issuer (JWT or introspection)"
             )

      submit(view, %{"name" => "Renamed"})

      assert %{name: "Renamed", sign_in_methods: [:jwt], trusted_issuer_ids: [id]} =
               stored(tenant, site)

      assert id == issuer.id
    end
  end
end
