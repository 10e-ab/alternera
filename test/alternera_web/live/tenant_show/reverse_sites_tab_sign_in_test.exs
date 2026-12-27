defmodule AlterneraWeb.TenantShow.ReverseSitesTabSignInTest do
  @moduledoc """
  The **Sign-in** group of the reverse site form (`sign_in`,
  `api_key_header`): a segmented Open / Optional / Required choice and a key
  header shown only off Open; the list badges a non-open site.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Proxy.ReverseSite

  setup %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "reverse-site-sign-in-admin-#{unique_id}@test.com",
        name: "Reverse Site Sign-in Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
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

  defp create_site(tenant, attrs \\ %{}) do
    tag = System.unique_integer([:positive])

    defaults = %{
      name: "Sign-in Site #{tag}",
      hostnames: ["sign-in-#{tag}.alternera-test.example"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }

    ReverseSite
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp new_site_params(overrides \\ %{}) do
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

  defp pick_mode(view, mode) do
    view |> element("#p0-reverse-site-sign-in-#{mode}") |> render_click()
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

  describe "the sign-in controls" do
    test "a new site starts on Open with no key header field", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)

      assert has_element?(view, "#p0-reverse-site-sign-in [role='radiogroup']")
      assert has_element?(view, "#p0-reverse-site-sign-in-open[aria-checked='true']")
      assert has_element?(view, "#p0-reverse-site-sign-in-required[aria-checked='false']")
      refute has_element?(view, "input#p0-reverse-site-api-key-header")
    end

    for mode <- [:open, :optional, :required] do
      test "saves sign_in #{mode}", %{conn: conn, tenant: tenant} do
        view = open_new_site_form(conn, tenant)
        pick_mode(view, unquote(mode))

        assert has_element?(
                 view,
                 "#p0-reverse-site-sign-in-#{unquote(mode)}[aria-checked='true']"
               )

        submit(view, new_site_params())

        refute has_element?(view, "#p0-reverse-site-error")
        assert [%{sign_in: unquote(mode), api_key_header: nil}] = stored_sites(tenant)
      end
    end

    test "the key header shows off Open and is saved", %{conn: conn, tenant: tenant} do
      view = open_new_site_form(conn, tenant)
      pick_mode(view, :required)

      assert has_element?(
               view,
               "input#p0-reverse-site-api-key-header[placeholder='Authorization: Bearer']"
             )

      submit(view, new_site_params(%{"api_key_header" => "x-api-key"}))

      assert [%{sign_in: :required, api_key_header: "x-api-key"}] = stored_sites(tenant)
    end

    test "emptying the key header on an edit saves nil", %{conn: conn, tenant: tenant} do
      site = create_site(tenant, %{sign_in: :optional, api_key_header: "x-api-key"})
      view = open_edit_form(conn, tenant, site)

      assert has_element?(view, "#p0-reverse-site-sign-in-optional[aria-checked='true']")
      assert has_element?(view, "input#p0-reverse-site-api-key-header[value='x-api-key']")

      submit(view, %{"api_key_header" => ""})

      refute has_element?(view, "#p0-reverse-site-error")
      assert %{sign_in: :optional, api_key_header: nil} = stored(tenant, site)
    end

    test "editing a site back to Open saves it", %{conn: conn, tenant: tenant} do
      site = create_site(tenant, %{sign_in: :required})
      view = open_edit_form(conn, tenant, site)
      pick_mode(view, :open)

      refute has_element?(view, "input#p0-reverse-site-api-key-header")
      submit(view, %{})

      assert stored(tenant, site).sign_in == :open
    end
  end

  test "the list badges optional and required sites", %{conn: conn, tenant: tenant} do
    optional = create_site(tenant, %{sign_in: :optional})
    required = create_site(tenant, %{sign_in: :required})
    open = create_site(tenant)
    view = open_tab(conn, tenant)

    assert has_element?(view, "#site-sign-in-#{optional.id}", "Sign-in: optional")
    assert has_element?(view, "#site-sign-in-#{required.id}", "Sign-in: required")
    refute has_element?(view, "#site-sign-in-#{open.id}")
  end
end
