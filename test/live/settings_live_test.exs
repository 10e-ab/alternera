defmodule AlterneraProxyWeb.SettingsLiveTest do
  @moduledoc """
  Tests for the Settings LiveView.
  Tests user preferences and tenant configuration management.

  NOTE: Many tests are skipped because the actual UI implementation differs
  from what was expected in the test specifications.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SSL.TenantCertificate

  setup do
    unique_id = System.unique_integer([:positive])

    # Create test tenant
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        redaction_enabled: false,
        ignored_hosts: ["example.com"]
      })

    # Create test user
    user =
      create_user(%{
        email: "settings-#{unique_id}@test.com",
        name: "Settings User #{unique_id}",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Membership is already created by create_user when current_tenant_id is set

    {:ok, user: user, tenant: tenant, unique_id: unique_id}
  end

  describe "mount and initial state" do
    test "loads user settings", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, html} = live(conn, "/settings")

      assert html =~ "Settings"
      assert has_element?(view, "#settings-preferences-form")

      # Should show current timezone
      assert html =~ user.timezone
      # Should show auto-pause setting
      if user.auto_pause_on_expand do
        assert has_element?(view, "input[type='checkbox'][checked]")
      end
    end

    test "shows timezone options", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings")

      # Check timezone select has common options
      html = render(view)
      assert html =~ "US/Eastern"
      assert html =~ "Europe/London"
      assert html =~ "Asia/Tokyo"
    end
  end

  describe "user preferences" do
    test "updates timezone", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings")

      # A change saves at once and says so in the card's header.
      refute has_element?(view, "#settings-preferences-saved")

      view
      |> form("#settings-preferences-form", %{"form" => %{"timezone" => "US/Eastern"}})
      |> render_change()

      assert has_element?(view, "#settings-preferences-saved", "Saved")
      refute has_element?(view, "#settings-preferences-form button[type='submit']")

      html = render(view)
      assert html =~ "US/Eastern"

      # Verify user was updated
      updated_user =
        AlterneraProxy.Accounts.User
        |> Ash.get!(user.id, authorize?: false)

      assert updated_user.timezone == "US/Eastern"
    end
  end

  describe "preferences save on change" do
    test "a ticked box saves at once, and the window-focus note sits behind More", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/settings")

      assert has_element?(view, "[data-setting='pause_on_focus_lost'] button", "More")

      view
      |> form("#settings-preferences-form", %{"form" => %{"auto_pause_on_expand" => "true"}})
      |> render_change()

      assert Ash.get!(AlterneraProxy.Accounts.User, user.id, authorize?: false).auto_pause_on_expand

      assert has_element?(view, "#settings-auto-pause-on-expand[checked]")
    end

    test "the old tab ids open their pages", %{conn: conn, user: user} do
      {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=api")
      assert has_element?(view, "#settings-nav-api[aria-current='page']", "Your API keys")

      {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=certificates")

      assert has_element?(
               view,
               "#settings-nav-certificates[aria-current='page']",
               "Certificates to install"
             )

      # Ids that are not page ids any more land on their page, which the URL
      # then names.
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        conn
        |> live("/settings?settings_tab=user")
        |> follow_redirect(conn, "/settings?settings_tab=preferences")

      assert has_element?(view, "#settings-nav-preferences[aria-current='page']")

      {:ok, view, _html} =
        conn
        |> live("/settings?settings_tab=security")
        |> follow_redirect(conn, "/settings?settings_tab=password")

      assert has_element?(view, "#settings-nav-password[aria-current='page']")
    end
  end

  describe "tab navigation" do
    test "switches between tabs", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, html} = live(conn, "/settings")

      # Should start on user preferences tab
      assert html =~ "Preferences"

      # Switch to security tab
      view
      |> element("#settings-nav-password")
      |> render_click()

      html = render(view)
      assert html =~ "Change Password"

      # Switch to API keys
      view
      |> element("#settings-nav-api")
      |> render_click()

      html = render(view)
      assert html =~ "API keys"
    end
  end

  describe "the header's API key count" do
    test "follows a key created on the page", %{conn: conn, user: user, tenant: tenant} do
      {:ok, view, _html} = live(log_in_user(conn, user), "/settings?settings_tab=api")
      assert has_element?(view, "#settings-stats-api-keys", "0 API keys")

      view |> element("button[phx-click='show_create_modal']") |> render_click()

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{
          "name" => "header-count",
          "tenant_id" => tenant.id,
          "role" => "log_viewer",
          "expires_in_days" => "30"
        }
      })
      |> render_submit()

      assert has_element?(view, "#settings-stats-api-keys", "1 API key")
    end
  end

  describe "API keys tab pagination" do
    # The control used to be gated in the template on a hardcoded
    # `total_count > 10`; it is now driven by the page count the shared
    # `AlterneraProxyWeb.Live.Shared.Pagination` helper computes.

    test "a table that exactly fills one page renders no pagination control", %{
      conn: conn,
      user: user,
      tenant: tenant,
      unique_id: unique_id
    } do
      names = create_user_api_keys(user, tenant, unique_id, 10)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/settings")

      html = view |> element("#settings-nav-api") |> render_click()

      assert length(names_shown(html, names)) == 10
      refute has_element?(view, "button[phx-click='api_keys_page']")
    end

    test "one row past a full page opens a second page holding it", %{
      conn: conn,
      user: user,
      tenant: tenant,
      unique_id: unique_id
    } do
      names = create_user_api_keys(user, tenant, unique_id, 11)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/settings")

      first_page =
        view
        |> element("#settings-nav-api")
        |> render_click()
        |> names_shown(names)

      assert length(first_page) == 10

      assert has_element?(view, "button[phx-click='api_keys_page'][phx-value-page='2']")

      second_page =
        view
        |> element("button[phx-click='api_keys_page'][phx-value-page='2']")
        |> render_click()
        |> names_shown(names)

      # The one key the first page could not hold, and no other.
      assert length(second_page) == 1
      assert MapSet.new(first_page ++ second_page) == MapSet.new(names)
    end
  end

  describe "SSL certificates tab" do
    test "shows no-active-CA warning when the tenant has no active CA", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings?settings_tab=certificates")

      html = render(view)

      # No system/app CA anymore — a tenant with no active CA cannot intercept
      # HTTPS, so the tab surfaces a warning instead of a CA download.
      assert html =~ "No active CA"
      assert html =~ "HTTPS interception disabled"
      refute html =~ "/download-certificate"
    end

    test "does not reference the removed application CA", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings?settings_tab=certificates")

      html = render(view)

      assert html =~ "Certificates to install"
      assert html =~ "there is no shared application CA"
      refute html =~ "Application CA Certificate"
    end

    test "displays tenant certificates with active status", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Create a tenant certificate
      {:ok, cert} =
        TenantCertificate.create(
          %{
            tenant_id: tenant.id,
            name: "Test CA Certificate",
            description: "Test certificate",
            cert_type: :generated,
            country: "US",
            state: "CA",
            city: "San Francisco",
            organization: "Test Org",
            common_name: "Test CA",
            validity_days: 365,
            key_size: 2048,
            ca_cert_pem: "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----",
            fingerprint: "ABC123",
            valid_from: DateTime.utc_now(),
            valid_until: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          tenant: tenant.id,
          authorize?: false
        )

      # Activate the certificate
      {:ok, _cert} =
        TenantCertificate.activate(cert, authorize?: false)

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings?settings_tab=certificates")

      html = render(view)

      # Should show tenant certificate
      assert html =~ "Test CA Certificate"
      assert html =~ "Test certificate"
      assert html =~ "Active"
      assert html =~ "/api/certificates/tenant/"
    end

    test "shows the active tenant CA card when a tenant cert is active", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Create an active tenant certificate
      {:ok, cert} =
        TenantCertificate.create(
          %{
            tenant_id: tenant.id,
            name: "Active Tenant CA",
            cert_type: :generated,
            ca_cert_pem: "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----",
            fingerprint: "DEF456",
            valid_from: DateTime.utc_now(),
            valid_until: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          tenant: tenant.id,
          authorize?: false
        )

      # Activate the certificate
      {:ok, _cert} =
        TenantCertificate.activate(cert, authorize?: false)

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings?settings_tab=certificates")

      html = render(view)

      # The active tenant CA drives the guide — its card is shown, not a warning.
      # The download link targets the CA cert by id (download_tenant_ca/:id).
      assert html =~ "Active Tenant CA"
      assert html =~ "Active CA"
      assert html =~ "/api/certificates/tenant/#{cert.id}/download"
      refute html =~ "No active CA"
    end

    test "switches to certificates tab via settings_tab parameter", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/settings")

      # Initially on Preferences
      assert has_element?(view, "#settings-preferences-form")

      # Switch to the certificates page
      view
      |> element("#settings-nav-certificates")
      |> render_click()

      html = render(view)
      assert html =~ "Certificates to install"
      assert html =~ "enable HTTPS interception"
    end
  end

  # Names end in a marker so "key-1-1-x" is never a substring of "key-1-10-x".
  defp create_user_api_keys(user, tenant, unique_id, count) do
    Enum.map(1..count, fn n ->
      name = "key-#{unique_id}-#{n}-x"
      create_api_key(user, tenant, %{name: name})
      name
    end)
  end

  defp names_shown(html, names), do: Enum.filter(names, &String.contains?(html, &1))

  # Helper functions are provided by AlterneraProxy.TestHelpers
end
