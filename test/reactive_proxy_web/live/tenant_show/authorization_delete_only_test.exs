defmodule ReactiveProxyWeb.TenantShow.AuthorizationDeleteOnlyTest do
  @moduledoc """
  Authorization profiles block deleting a tenant, and a move back to the
  free-tier default is never gated. So once licensing stops covering
  `:auth_profiles`, the Authorization tab stays for as long as the tenant
  holds profiles — in a delete-only mode: the list and its delete buttons, a
  notice, no credentials or token status, and nothing that creates, edits,
  toggles or fetches. With no profiles left the tab is hidden and its URL id
  lands on the default tab.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Testing.AuthProfile

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=authorization"

  # Scoped to this test process and the LiveView it spawns.
  defp put_auth_profiles_feature(enabled) do
    global = Application.get_env(:reactive_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :auth_profiles, enabled))
  end

  defp create_profile(tenant, attrs \\ %{}) do
    defaults = %{
      name: "Profile #{System.unique_integer([:positive])}",
      host_pattern: "host-#{System.unique_integer([:positive])}.example.com",
      grant_type: :static_token,
      static_token: "tok-#{System.unique_integer([:positive])}"
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp profiles(tenant), do: Ash.read!(AuthProfile, tenant: tenant.id, authorize?: false)

  describe "unlicensed with profiles left" do
    test "the tab stays, delete-only, and shows no credentials", %{conn: conn, tenant: tenant} do
      profile =
        create_profile(tenant, %{
          name: "Lapsed Profile",
          host_pattern: "lapsed.example.com",
          static_token: "super-secret-token-value"
        })

      put_auth_profiles_feature(false)

      {:ok, view, html} = live(conn, tab_path(tenant))

      assert has_element?(view, "button[data-tab-item]", "Authorization")
      assert has_element?(view, "#authorization-delete-only-notice")
      assert has_element?(view, "#auth-profiles-table", "Lapsed Profile")

      refute html =~ "super-secret-token-value"
      refute render(view) =~ "super-secret-token-value"

      # Everything that creates, edits, toggles or fetches is gone...
      refute has_element?(view, "#new-auth-profile")
      refute has_element?(view, "#fetch-token-#{profile.id}")
      refute has_element?(view, "#toggle-profile-#{profile.id}")
      refute has_element?(view, "#edit-profile-#{profile.id}")
      refute has_element?(view, "#auth-profile-form")

      # ...and the delete stays.
      assert has_element?(view, "#delete-profile-#{profile.id}")
    end

    test "hand-sent writes and token fetches are refused", %{conn: conn, tenant: tenant} do
      profile = create_profile(tenant, %{name: "Untouched", enabled: true})
      put_auth_profiles_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      component = with_target(view, "#authorization-tab")

      render_click(component, "show_create_profile_modal", %{})
      render_click(component, "edit_profile", %{"id" => profile.id})
      refute has_element?(view, "#auth-profile-form")

      render_click(component, "toggle_enabled", %{"id" => profile.id})
      render_click(component, "fetch_token_now", %{"id" => profile.id})

      render_submit(component, "save_profile", %{
        "profile_form" => %{
          "name" => "Sneaked In",
          "host_pattern" => "sneaked.example.com",
          "grant_type" => "static_token",
          "enabled" => "true",
          "header_prefix" => "Bearer",
          "static_token" => "tok",
          "static_token_expires_at" => ""
        }
      })

      assert [%{name: "Untouched", enabled: true}] = profiles(tenant)
    end

    test "a profile can be deleted, and the tab stays while another is left", %{
      conn: conn,
      tenant: tenant
    } do
      doomed = create_profile(tenant, %{name: "Doomed"})
      kept = create_profile(tenant, %{name: "Kept"})
      put_auth_profiles_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      view |> element("#delete-profile-#{doomed.id}") |> render_click()

      assert [%{name: "Kept"}] = profiles(tenant)
      refute has_element?(view, "#delete-profile-#{doomed.id}")
      assert has_element?(view, "#delete-profile-#{kept.id}")
      assert has_element?(view, "button[data-tab-item]", "Authorization")
    end

    test "deleting the last profile hides the tab and moves to the default tab", %{
      conn: conn,
      tenant: tenant
    } do
      profile = create_profile(tenant)
      put_auth_profiles_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      assert has_element?(view, "button[data-tab-item]", "Authorization")

      view |> element("#delete-profile-#{profile.id}") |> render_click()

      assert profiles(tenant) == []
      path = assert_patch(view)
      assert path =~ "tenants_tab=settings"
      refute has_element?(view, "button[data-tab-item]", "Authorization")
      assert has_element?(view, "#settings-tab")
    end
  end

  describe "unlicensed with no profiles" do
    test "the tab is hidden and its URL id lands on the default tab", %{
      conn: conn,
      tenant: tenant
    } do
      put_auth_profiles_feature(false)

      assert {:error, {:live_redirect, %{to: to}}} = live(conn, tab_path(tenant))
      assert to =~ "tenants_tab=settings"

      {:ok, view, _html} = live(conn, to)
      refute has_element?(view, "button[data-tab-item]", "Authorization")
      refute has_element?(view, "#authorization-delete-only-notice")
      assert has_element?(view, "#settings-tab")
    end
  end

  describe "licensed" do
    test "the tab is unchanged", %{conn: conn, tenant: tenant} do
      profile = create_profile(tenant)
      put_auth_profiles_feature(true)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      refute has_element?(view, "#authorization-delete-only-notice")
      assert has_element?(view, "#new-auth-profile")
      assert has_element?(view, "#fetch-token-#{profile.id}")
      assert has_element?(view, "#toggle-profile-#{profile.id}")
      assert has_element?(view, "#edit-profile-#{profile.id}")
      assert has_element?(view, "#delete-profile-#{profile.id}")
    end
  end
end
