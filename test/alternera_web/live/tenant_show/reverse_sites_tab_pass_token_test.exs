defmodule AlterneraWeb.TenantShow.ReverseSitesTabPassTokenTest do
  @moduledoc """
  "Pass the token on to the upstream" in the reverse site form
  (`pass_token_upstream`): a checkbox under the trusted issuers once the
  token method is ticked, a hidden field that keeps the stored choice while
  Sign-in is Open or the token method is not ticked.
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

  describe "pass the token on" do
    test "the checkbox shows with the token method only, off by default", %{
      conn: conn,
      tenant: tenant
    } do
      create_issuer(tenant)
      view = open_new_site_form(conn, tenant)
      refute has_element?(view, "#p0-reverse-site-pass-token-upstream")

      pick_mode(view, :required)
      refute has_element?(view, "#p0-reverse-site-pass-token-upstream")

      change(view, %{"sign_in_methods" => ["", "jwt"]})

      assert has_element?(view, "#p0-reverse-site-pass-token-upstream:not([checked])")
      assert has_element?(view, "label", "Pass the token on to the upstream")
      assert has_element?(view, "#p0-reverse-site-sign-in", "checks the same token itself")
    end

    test "a ticked checkbox is saved", %{conn: conn, tenant: tenant} do
      issuer = create_issuer(tenant)
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)
      change(view, %{"sign_in_methods" => ["", "jwt"]})

      submit(
        view,
        new_site_params(%{
          "sign_in_methods" => ["", "jwt"],
          "trusted_issuer_ids" => ["", issuer.id],
          "pass_token_upstream" => "true"
        })
      )

      refute has_element?(view, "#p0-reverse-site-error")
      assert [%{pass_token_upstream: true}] = stored_sites(tenant)
    end

    test "an edit shows the stored choice and unticking it turns it off", %{
      conn: conn,
      tenant: tenant
    } do
      issuer = create_issuer(tenant)

      site =
        create_site(tenant, %{
          sign_in: :required,
          sign_in_methods: [:jwt],
          trusted_issuer_ids: [issuer.id],
          pass_token_upstream: true
        })

      view = open_edit_form(conn, tenant, site)
      assert has_element?(view, "#p0-reverse-site-pass-token-upstream[checked]")

      submit(view, %{"pass_token_upstream" => "false"})

      assert %{pass_token_upstream: false} = stored(tenant, site)
    end

    test "going to Open, or unticking the token method, keeps the choice", %{
      conn: conn,
      tenant: tenant
    } do
      issuer = create_issuer(tenant)

      site =
        create_site(tenant, %{
          sign_in: :required,
          sign_in_methods: [:jwt, :api_key],
          trusted_issuer_ids: [issuer.id],
          pass_token_upstream: true
        })

      view = open_edit_form(conn, tenant, site)
      change(view, %{"sign_in_methods" => ["", "api_key"]})
      refute has_element?(view, "#p0-reverse-site-pass-token-upstream")

      assert has_element?(
               view,
               "input[type='hidden'][name='site_form[pass_token_upstream]'][value='true']"
             )

      pick_mode(view, :open)
      refute has_element?(view, "#p0-reverse-site-pass-token-upstream")
      submit(view, %{})

      assert %{sign_in: :open, pass_token_upstream: true} = stored(tenant, site)
    end
  end
end
