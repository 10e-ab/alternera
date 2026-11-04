defmodule AlterneraProxyWeb.TenantShow.TrustedIssuersTabTest do
  @moduledoc """
  The Trusted issuers section of the Reverse Sites tab
  (`TenantShow.TrustedIssuersTab`): list, create, edit, turn off and on,
  delete. Creating one or changing what it trusts needs the `client_auth`
  licence; without it New and the trust fields are disabled under a notice,
  and renaming, turning off and deleting still work.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.TrustedIssuer
  alias AlterneraProxy.Licensing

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
          audiences: ["orders-api", "billing-api"]
        },
        attrs
      ),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=reverse_sites")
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

  describe "with the client_auth licence" do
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
      refute has_element?(view, "#trusted-issuers-unlicensed")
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

    test "a new issuer shows in the site form at once", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      view |> element("#new-trusted-issuer") |> render_click()

      submit(view, %{
        "name" => "Fresh",
        "issuer" => "https://fresh.example.com/",
        "jwks_url" => "https://fresh.example.com/jwks.json",
        "audiences" => "orders-api"
      })

      [issuer] = stored_issuers(tenant)

      view |> element("#new-reverse-site") |> render_click()
      view |> element("#reverse-site-sign-in-optional") |> render_click()

      view
      |> form("form#reverse-site-form", %{"site_form" => %{"sign_in_methods" => ["", "jwt"]}})
      |> render_change()

      assert has_element?(view, "#reverse-site-trusted-issuer-#{issuer.id}")
    end
  end

  describe "without the client_auth licence" do
    setup do
      set_client_auth(false)
      :ok
    end

    test "the list shows, New is disabled under a notice", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_tab(conn, tenant)

      assert has_element?(view, "#trusted-issuers-unlicensed", "client auth licence")
      assert has_element?(view, "#new-trusted-issuer[disabled]")
      assert has_element?(view, "#trusted-issuer-state-#{issuer.id}", "Active")
    end

    test "an edit renames, with the trust fields disabled", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_tab(conn, tenant)
      view |> element("#edit-trusted-issuer-#{issuer.id}") |> render_click()

      assert has_element?(view, "#trusted-issuer-form-unlicensed")
      assert has_element?(view, "#trusted-issuer-issuer[disabled]")
      assert has_element?(view, "#trusted-issuer-audiences[disabled]")

      submit(view, %{"name" => "Renamed"})

      refute has_element?(view, "form#trusted-issuer-form")

      assert %{name: "Renamed", audiences: ["orders-api", "billing-api"]} =
               stored(tenant, issuer)
    end

    test "turning off and deleting still work", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_tab(conn, tenant)

      view |> element("#toggle-trusted-issuer-#{issuer.id}") |> render_click()
      refute stored(tenant, issuer).active

      view |> element("#delete-trusted-issuer-#{issuer.id}") |> render_click()
      assert stored_issuers(tenant) == []
    end
  end
end
