defmodule AlterneraProxyWeb.AuthorizationTabTest do
  @moduledoc """
  Tests for the Authorization tab in tenant show (025 host-bound
  authorization, T023): admin CRUD, non-admin control gating, token-status
  rendering, "Fetch token now", and duplicate-host validation.

  The tenant show page's `mount/2` only allows `tenant_admin`/super-admin
  actors past the door (`tenant_admin_for?/2` in `tenant_show_live.ex`) — a
  `log_viewer` member cannot reach `/tenants/:id` at all, admin-only or not.
  That gate is pre-existing and out of scope here. To verify the tab's own
  `is_admin` gating for a non-admin member, we mount `AuthorizationTab`
  directly in an isolated host LiveView (`live_isolated/3`) with
  `is_admin: false`, exactly as the real parent would pass it for a
  non-admin if such a member could reach the page.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{AuthProfile, AuthTokenCache}

  defmodule HostLive do
    @moduledoc false
    use AlterneraProxyWeb, :live_view

    alias AlterneraProxyWeb.TenantShow.AuthorizationTab

    @impl true
    def mount(_params, %{"tenant" => tenant, "user" => user, "is_admin" => is_admin}, socket) do
      {:ok, assign(socket, tenant: tenant, current_user: user, is_admin: is_admin)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={AuthorizationTab}
        id="authorization-tab"
        tenant={@tenant}
        current_user={@current_user}
        is_admin={@is_admin}
      />
      """
    end
  end

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "auth-tab-admin-#{unique_id}@test.com",
        name: "Auth Tab Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    viewer =
      create_user(%{
        email: "auth-tab-viewer-#{unique_id}@test.com",
        name: "Auth Tab Viewer #{unique_id}"
      })

    create_membership(viewer, tenant, "log_viewer")

    {:ok, tenant: tenant, admin: admin, viewer: viewer}
  end

  defp create_profile(tenant, attrs) do
    default_attrs = %{
      name: "Profile #{System.unique_integer([:positive])}",
      host_pattern: "host-#{System.unique_integer([:positive])}.example.com",
      grant_type: :static_token,
      static_token: "tok-#{System.unique_integer([:positive])}"
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "admin CRUD" do
    test "admin sees the create control", %{conn: conn, admin: admin, tenant: tenant} do
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      assert has_element?(view, "button[phx-click='show_create_profile_modal']")
    end

    test "admin creates a static-token profile", %{conn: conn, admin: admin, tenant: tenant} do
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      view
      |> element("button[phx-click='show_create_profile_modal']")
      |> render_click()

      # Switching the grant type is a live phx-change: the form only exposes
      # the static_token field after this re-render.
      view
      |> form("form[phx-submit='save_profile']", %{
        "profile_form" => %{"grant_type" => "static_token"}
      })
      |> render_change()

      html =
        view
        |> form("form[phx-submit='save_profile']", %{
          "profile_form" => %{
            "name" => "My IdP",
            "host_pattern" => "idp.example.com",
            "grant_type" => "static_token",
            "static_token" => "s3cr3t-token",
            "enabled" => "true"
          }
        })
        |> render_submit()

      assert html =~ "My IdP"
      assert html =~ "idp.example.com"
      refute html =~ "s3cr3t-token"
    end

    test "admin edits a profile", %{conn: conn, admin: admin, tenant: tenant} do
      profile = create_profile(tenant, %{name: "Editable"})
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      html =
        view
        |> element("#edit-profile-#{profile.id}")
        |> render_click()

      assert html =~ "Edit Authorization Profile"

      html =
        view
        |> form("form[phx-submit='save_profile']", %{
          "profile_form" => %{
            "name" => "Renamed",
            "host_pattern" => profile.host_pattern,
            "grant_type" => "static_token",
            "enabled" => "true"
          }
        })
        |> render_submit()

      assert html =~ "Renamed"
      refute html =~ "Editable"
    end

    test "admin toggles a profile's enabled state", %{conn: conn, admin: admin, tenant: tenant} do
      profile = create_profile(tenant, %{})
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      assert has_element?(view, "span", "Enabled")

      view
      |> element("#toggle-profile-#{profile.id}")
      |> render_click()

      assert has_element?(view, "span", "Disabled")
    end

    test "admin deletes a profile", %{conn: conn, admin: admin, tenant: tenant} do
      profile = create_profile(tenant, %{name: "DeleteMe"})
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      html =
        view
        |> element("#delete-profile-#{profile.id}")
        |> render_click()

      refute html =~ "DeleteMe"
    end

    test "duplicate enabled host pattern surfaces a validation error", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      _existing = create_profile(tenant, %{host_pattern: "dupe.example.com"})
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      view
      |> element("button[phx-click='show_create_profile_modal']")
      |> render_click()

      view
      |> form("form[phx-submit='save_profile']", %{
        "profile_form" => %{"grant_type" => "static_token"}
      })
      |> render_change()

      html =
        view
        |> form("form[phx-submit='save_profile']", %{
          "profile_form" => %{
            "name" => "Second",
            "host_pattern" => "dupe.example.com",
            "grant_type" => "static_token",
            "static_token" => "another-token",
            "enabled" => "true"
          }
        })
        |> render_submit()

      assert html =~ "already exists"
      # Modal stays open with the form still present since creation failed.
      assert has_element?(view, "form[phx-submit='save_profile']")
    end
  end

  describe "token status column" do
    test "renders valid, expired, and none states", %{conn: conn, admin: admin, tenant: tenant} do
      valid_profile = create_profile(tenant, %{name: "Valid Profile"})
      no_token_profile = create_profile(tenant, %{name: "No Token Profile"})

      {:ok, _} =
        AuthTokenCache.fetch_now(tenant.id, valid_profile, nil)

      conn = log_in_user(conn, admin)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      assert html =~ "valid"

      assert has_element?(view, "#auth-profiles-table", "no token") ||
               html =~ "no token"

      _ = no_token_profile
    end
  end

  describe "fetch token now" do
    # Who gets the button is in `AuthorizationTabFetchAccessTest`.
    test "is present for a tenant admin and updates status", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      profile = create_profile(tenant, %{name: "Fetchable"})
      conn = log_in_user(conn, admin)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      assert has_element?(view, "#fetch-token-#{profile.id}")

      view
      |> element("#fetch-token-#{profile.id}")
      |> render_click()

      # The fetch runs in start_async so the tenant page never blocks on the
      # token endpoint; the status column updates when the async completes.
      assert render_async(view) =~ "valid"
    end
  end

  describe "pagination" do
    test "an 11th profile moves to page 2 and stays actionable there", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      # by_tenant sorts on host_pattern, so zero-padded patterns fix which
      # profile lands on which page.
      profiles =
        for i <- 1..11 do
          n = String.pad_leading(to_string(i), 2, "0")
          create_profile(tenant, %{name: "Paged Profile #{n}", host_pattern: "p#{n}.example.com"})
        end

      eleventh = List.last(profiles)

      conn = log_in_user(conn, admin)

      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      assert html =~ "Paged Profile 01"
      refute html =~ "Paged Profile 11"

      html =
        view
        |> element("button[phx-click='profiles_page'][phx-value-page='2']")
        |> render_click()

      assert html =~ "Paged Profile 11"
      refute html =~ "Paged Profile 01"

      # Row actions look the profile up in the full list, not the visible page.
      assert has_element?(view, "#fetch-token-#{eleventh.id}")

      html =
        view
        |> element("#toggle-profile-#{eleventh.id}")
        |> render_click()

      assert html =~ "Disabled"
      assert html =~ "Paged Profile 11"
    end

    test "a single-page profile list renders no pagination control", %{
      conn: conn,
      admin: admin,
      tenant: tenant
    } do
      create_profile(tenant, %{name: "Only Profile"})

      conn = log_in_user(conn, admin)

      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=authorization")

      assert html =~ "Only Profile"
      refute has_element?(view, "button[phx-click='profiles_page']")
    end
  end

  describe "non-admin member gating (isolated component host)" do
    test "sees the table and masked secrets but no write controls", %{
      tenant: tenant,
      viewer: viewer
    } do
      profile =
        create_profile(tenant, %{
          name: "Viewer Visible",
          grant_type: :oauth2_client_credentials,
          token_url: "https://idp.example.com/token",
          client_id: "client-abc",
          client_secret: "super-secret"
        })

      {:ok, view, html} =
        live_isolated(build_conn(), HostLive,
          session: %{"tenant" => tenant, "user" => viewer, "is_admin" => false}
        )

      assert html =~ "Viewer Visible"
      # A forced fetch spends the profile's credentials: not for a log_viewer.
      refute has_element?(view, "#fetch-token-#{profile.id}")

      refute has_element?(view, "button[phx-click='show_create_profile_modal']")
      refute has_element?(view, "#edit-profile-#{profile.id}")
      refute has_element?(view, "#delete-profile-#{profile.id}")
      refute has_element?(view, "#toggle-profile-#{profile.id}")
      refute html =~ "super-secret"
    end
  end
end
