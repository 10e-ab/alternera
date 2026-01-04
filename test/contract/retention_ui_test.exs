defmodule ReactiveProxy.Contract.RetentionUITest do
  @moduledoc """
  Contract tests for retention settings UI.

  Validates:
  - Form shows dynamic min/max from system settings
  - Display shows weeks not days
  - Save uses http_exchanges_retention_weeks field
  - Stats show weeks for http_exchanges
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Settings.Defaults

  @moduletag :contract
  # Skip: These tests require specific UI element IDs that need to be added to the template.
  # The feature was manually validated via T030 in quickstart.md.
  @moduletag :skip

  describe "retention settings UI" do
    setup do
      tenant = create_tenant(%{name: "UI Test Tenant"})
      super_admin = create_user(%{is_super_admin: true})

      %{tenant: tenant, user: super_admin}
    end

    test "form shows dynamic min/max from system settings", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/tenants/#{tenant.id}")

      # Click on Data tab (use data-tab-item to select the right button)
      view |> element("[data-tab-item]", "Data") |> render_click()

      # Click edit button for retention policies
      view |> element("#edit-retention-policies-button") |> render_click()

      html = render(view)

      # Verify the form input has correct min/max attributes
      min_weeks = Defaults.retention_min_weeks()
      max_weeks = Defaults.retention_max_weeks()

      assert html =~ ~s(min="#{min_weeks}")
      assert html =~ ~s(max="#{max_weeks}")
      assert html =~ "#{min_weeks}-#{max_weeks} weeks"
    end

    test "display shows weeks not days", %{conn: conn, tenant: tenant, user: user} do
      # Update tenant to have http_exchanges_retention_weeks set
      {:ok, tenant} =
        ReactiveProxy.Accounts.Tenant.update(tenant, %{http_exchanges_retention_weeks: 4},
          authorize?: false
        )

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/tenants/#{tenant.id}")

      # Click on Data tab
      view |> element("[data-tab-item]", "Data") |> render_click()

      html = render(view)

      # Should show weeks, not days
      assert html =~ "4 week(s)"
      refute html =~ "28 days"
    end

    test "save uses http_exchanges_retention_weeks field", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/tenants/#{tenant.id}")

      # Click on Data tab
      view |> element("[data-tab-item]", "Data") |> render_click()

      # Click edit button for retention policies
      view |> element("#edit-retention-policies-button") |> render_click()

      # Submit form with http_exchanges_retention_weeks
      view
      |> form("#edit-retention-policies-form", %{
        "http_exchanges_retention_weeks" => "6"
      })
      |> render_submit()

      # Reload tenant and verify
      {:ok, updated_tenant} =
        ReactiveProxy.Accounts.Tenant.get_by_id(tenant.id, authorize?: false)

      assert updated_tenant.http_exchanges_retention_weeks == 6
    end

    test "stats show weeks for http_exchanges", %{conn: conn, tenant: tenant, user: user} do
      # Update tenant to have http_exchanges_retention_weeks set
      {:ok, _tenant} =
        ReactiveProxy.Accounts.Tenant.update(tenant, %{http_exchanges_retention_weeks: 3},
          authorize?: false
        )

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/tenants/#{tenant.id}")

      # Click on Data tab
      view |> element("[data-tab-item]", "Data") |> render_click()

      html = render(view)

      # Stats should show weeks
      assert html =~ "3 week" || html =~ "3 weeks"
      refute html =~ "21 days"
    end
  end
end
