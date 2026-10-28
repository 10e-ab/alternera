defmodule AlterneraProxyWeb.Components.ReplayModalAuthTest do
  @moduledoc """
  Tests for host-bound authorization in the Replay modal (025 T022/T024):

    * indicator visibility keyed to `AuthHostMatcher.match_url/2` (present only for
      an enabled matching profile; absent for no-match/disabled-only), and
      live recompute as the URL's host is edited (FR-023), and the Host
      header following that edit;
    * the header-injection seam `ReplayModal.resolve_outgoing_headers/4`
      extracted from `send_replay`'s `start_async` closure — unit-tested
      directly since the closure itself is awkward to drive in isolation
      (FR-020/FR-021/FR-024).

  `:static_token` profiles are used throughout so token acquisition never
  makes an HTTP call (no `Req.Test` stubbing needed): a valid static token
  exercises the success path, and one with a past `static_token_expires_at`
  exercises the failure path.

  `ReplayExecutor` itself is untouched by 025 — these tests exercise only the
  modal layer (`ReplayModal`).
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxyWeb.Components.ReplayModal

  defmodule HostLive do
    @moduledoc false
    use AlterneraProxyWeb, :live_view

    @impl true
    def mount(
          _params,
          %{"tenant_id" => tenant_id, "user" => user, "exchange_id" => exchange_id},
          socket
        ) do
      {:ok, assign(socket, tenant_id: tenant_id, user: user, exchange_id: exchange_id)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={AlterneraProxyWeb.Components.ReplayModal}
        id="replay-modal"
        open_exchange={@exchange_id}
        tenant_id={@tenant_id}
        current_user={@user}
      />
      """
    end
  end

  setup do
    tenant = create_tenant()
    user = create_user(%{name: "Replay Auth User", current_tenant_id: tenant.id})

    {:ok, tenant: tenant, user: user}
  end

  defp create_profile(tenant, attrs) do
    defaults = %{
      name: "Profile #{System.unique_integer([:positive])}",
      host_pattern: "idp-#{System.unique_integer([:positive])}.example.com",
      grant_type: :static_token,
      static_token: "tok-#{System.unique_integer([:positive])}"
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp mount_modal(tenant, user, exchange) do
    live_isolated(build_conn(), HostLive,
      session: %{"tenant_id" => tenant.id, "user" => user, "exchange_id" => exchange.id}
    )
  end

  describe "editing the URL's host" do
    test "the Host header follows it", %{tenant: tenant, user: user} do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      view
      |> form("#replay-modal-form")
      |> render_change(%{"url" => "https://other.example.com:8443/users/1", "_target" => ["url"]})

      view |> element("button[phx-value-tab='headers']") |> render_click()

      assert has_element?(
               view,
               "input[name='headers[0][value]'][value='other.example.com:8443']"
             )
    end
  end

  describe "indicator visibility (scenario 9)" do
    test "shown when the exchange host matches an enabled profile", %{tenant: tenant, user: user} do
      profile = create_profile(tenant, %{host_pattern: "api.example.com"})
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      assert has_element?(view, "#replay-auth-indicator")
      assert has_element?(view, "#replay-reauthorize")
      assert render(view) =~ profile.name
    end

    test "Manage link shown for tenant admins, hidden otherwise", %{tenant: tenant, user: user} do
      create_profile(tenant, %{host_pattern: "api.example.com"})
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      # The setup user is a tenant admin (create_user with current_tenant_id
      # auto-creates a tenant_admin membership) → link shown.
      {:ok, admin_view, _html} = mount_modal(tenant, user, exchange)
      assert has_element?(admin_view, "#replay-auth-indicator")
      assert has_element?(admin_view, "#replay-auth-manage-link")

      assert admin_view
             |> element("#replay-auth-manage-link")
             |> render() =~ "tenants_tab=authorization"

      # A test admin may replay but is no tenant admin: they see the
      # indicator but no link (the Authorization tab's page would bounce them
      # at mount).
      viewer = create_user(%{name: "Replay Test Admin"})
      create_membership(viewer, tenant, "test_admin")

      {:ok, viewer_view, _html} = mount_modal(tenant, viewer, exchange)
      assert has_element?(viewer_view, "#replay-auth-indicator")
      refute has_element?(viewer_view, "#replay-auth-manage-link")
    end

    test "re-authorize defaults ON when a profile matches on open", %{tenant: tenant, user: user} do
      create_profile(tenant, %{host_pattern: "api.example.com"})
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      assert has_element?(view, "#replay-reauthorize[checked]")
    end

    test "re-authorize defaults ON when a URL edit newly matches, and a manual uncheck survives further edits",
         %{tenant: tenant, user: user} do
      create_profile(tenant, %{host_pattern: "api.example.com"})
      exchange = create_exchange(tenant, %{url: "https://other.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      view
      |> form("#replay-modal-form")
      |> render_change(%{"url" => "https://api.example.com/users/123", "_target" => ["url"]})

      assert has_element?(view, "#replay-reauthorize[checked]")

      # Manual uncheck (the test harness merges DOM form values, so an absent
      # checkbox can't be expressed — an explicit non-"true" value behaves the
      # same in `form_changed`) ...
      view
      |> form("#replay-modal-form")
      |> render_change(%{
        "reauthorize" => "false",
        "_target" => ["reauthorize"]
      })

      refute has_element?(view, "#replay-reauthorize[checked]")

      # ... survives a URL edit that still matches the profile.
      view
      |> form("#replay-modal-form")
      |> render_change(%{"url" => "https://api.example.com/users/456", "_target" => ["url"]})

      refute has_element?(view, "#replay-reauthorize[checked]")
    end

    test "absent when no profile matches the exchange host", %{tenant: tenant, user: user} do
      create_profile(tenant, %{host_pattern: "other.example.com"})
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      refute has_element?(view, "#replay-auth-indicator")

      # ... but an admin gets the discovery hint linking to the management page.
      assert has_element?(view, "#replay-auth-nomatch-link")
    end

    test "no-match hint is hidden for non-admin members and when a profile matches", %{
      tenant: tenant,
      user: user
    } do
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      viewer = create_user(%{name: "Replay Test Admin"})
      create_membership(viewer, tenant, "test_admin")

      {:ok, viewer_view, _html} = mount_modal(tenant, viewer, exchange)
      assert has_element?(viewer_view, "#replay-modal-form")
      refute has_element?(viewer_view, "#replay-auth-nomatch-link")

      create_profile(tenant, %{host_pattern: "api.example.com"})

      {:ok, admin_view, _html} = mount_modal(tenant, user, exchange)
      assert has_element?(admin_view, "#replay-auth-indicator")
      refute has_element?(admin_view, "#replay-auth-nomatch-link")
    end

    test "absent when the only matching profile is disabled", %{tenant: tenant, user: user} do
      create_profile(tenant, %{host_pattern: "api.example.com", enabled: false})
      exchange = create_exchange(tenant, %{url: "https://api.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      refute has_element?(view, "#replay-auth-indicator")
    end

    test "recomputes live as the URL host is edited (FR-023)", %{tenant: tenant, user: user} do
      create_profile(tenant, %{host_pattern: "api.example.com"})
      exchange = create_exchange(tenant, %{url: "https://other.example.com/users/123"})

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      refute has_element?(view, "#replay-auth-indicator")

      view
      |> form("#replay-modal-form")
      |> render_change(%{"url" => "https://api.example.com/users/123", "_target" => ["url"]})

      assert has_element?(view, "#replay-auth-indicator")

      view
      |> form("#replay-modal-form")
      |> render_change(%{"url" => "https://other.example.com/users/123", "_target" => ["url"]})

      refute has_element?(view, "#replay-auth-indicator")
    end
  end

  describe "resolve_outgoing_headers/4" do
    test "reauthorize? false returns the base tuples byte-identically (scenario 7)", %{
      tenant: tenant
    } do
      profile = create_profile(tenant, %{host_pattern: "idp.example.com"})
      headers = [{"authorization", "Basic old-creds"}, {"Accept", "application/json"}]

      assert {:ok, ^headers} =
               ReplayModal.resolve_outgoing_headers(false, profile, tenant.id, headers)
    end

    test "no matching profile returns the base tuples unchanged even when checked" do
      headers = [{"Accept", "application/json"}]

      assert {:ok, ^headers} =
               ReplayModal.resolve_outgoing_headers(true, nil, "some-tenant-id", headers)
    end

    test "checked + valid token replaces Authorization under the recorded casing (scenario 8)", %{
      tenant: tenant
    } do
      profile =
        create_profile(tenant, %{
          host_pattern: "idp.example.com",
          static_token: "new-token-123",
          header_prefix: "Bearer"
        })

      headers = [{"authorization", "Basic old-creds"}, {"Accept", "application/json"}]

      assert {:ok, result} =
               ReplayModal.resolve_outgoing_headers(true, profile, tenant.id, headers)

      assert result == [{"authorization", "Bearer new-token-123"}, {"Accept", "application/json"}]
    end

    test "checked + no prior Authorization header appends the canonical key", %{tenant: tenant} do
      profile =
        create_profile(tenant, %{host_pattern: "idp.example.com", static_token: "tok-abc"})

      headers = [{"Accept", "application/json"}]

      assert {:ok, result} =
               ReplayModal.resolve_outgoing_headers(true, profile, tenant.id, headers)

      assert result == [{"Accept", "application/json"}, {"Authorization", "Bearer tok-abc"}]
    end

    test "checked + token-fetch failure surfaces the error, no replay (scenario 11)", %{
      tenant: tenant
    } do
      profile =
        create_profile(tenant, %{
          host_pattern: "idp.example.com",
          static_token: "expired-tok",
          static_token_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
        })

      headers = [{"Accept", "application/json"}]

      assert {:error, detail} =
               ReplayModal.resolve_outgoing_headers(true, profile, tenant.id, headers)

      assert detail =~ "expired"
    end
  end
end
