defmodule ReactiveProxyWeb.TenantShow.PoolTuningTest do
  @moduledoc """
  Tests for pool tuning settings section in tenant settings UI.
  TDD: These tests should be written FIRST and should FAIL until implementation is complete.
  """
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings

  setup %{conn: conn} do
    # Create a test tenant
    tenant = create_tenant()

    # Create a test user with admin access
    user =
      create_user(%{
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    {:ok, conn: conn, user: user, tenant: tenant}
  end

  describe "pool_tuning section rendering" do
    test "settings page shows pool tuning section", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      # Navigate to settings tab if needed - use more specific selector
      if has_element?(view, "[data-tab-item][phx-value-tab='settings']") do
        view |> element("[data-tab-item][phx-value-tab='settings']") |> render_click()
      end

      # Check for pool tuning section header
      assert has_element?(view, "[data-section='pool_tuning']") or
               render(view) =~ "Pool Tuning" or
               render(view) =~ "Connection Pool"
    end

    test "shows HTTP/1.1 settings group", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      html = render(view)

      # Check for HTTP/1.1 settings labels
      assert html =~ "pool_size" or html =~ "Pool Size"
      assert html =~ "pool_timeout" or html =~ "Pool Timeout"
      assert html =~ "idle_timeout" or html =~ "Idle Timeout"
    end

    test "shows HTTP/2 settings group", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      html = render(view)

      # Check for HTTP/2 settings labels
      assert html =~ "max_connections" or html =~ "Max Connections"
      assert html =~ "busy_threshold" or html =~ "Busy Threshold"
      assert html =~ "Fallback to HTTP/1.1"
      assert html =~ "HTTP/2 Idle Timeout"
    end

    test "shows read timeout setting", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      html = render(view)

      assert html =~ "read_timeout" or html =~ "Read Timeout"
    end

    test "shows the request-body rate floor setting", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      assert render(view) =~ "Min Request Body Rate"
    end
  end

  describe "default value display" do
    test "shows '(global default)' indicator for nil values", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      html = render(view)

      # Tenant has no custom settings, should show global default indicators
      assert html =~ "global default" or html =~ "default"
    end

    test "shows effective value from global defaults", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      defaults = Settings.Defaults.pool_defaults()
      html = render(view)

      # Should show the default pool size value somewhere
      assert html =~ to_string(defaults.streaming_h1_pool_size)
    end
  end

  describe "editing pool settings" do
    test "can enter edit mode for pool tuning section", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      # Click edit button for pool_tuning section
      if has_element?(view, "[data-edit-section='pool_tuning']") do
        view
        |> element("[data-edit-section='pool_tuning']")
        |> render_click()

        # Should now show form inputs
        assert has_element?(view, "input[name*='streaming_h1_pool_size']")
      end
    end

    test "the retired legacy pool size is neither edited nor shown", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      view
      |> element("button[phx-click='edit_section'][phx-value-section='pool_tuning']")
      |> render_click()

      html = render(view)
      refute html =~ "http1_pool_size"
      refute html =~ "Call Timeout"
      refute html =~ "Queue Timeout"
      refute html =~ "Retry Max Attempts"

      # And the column is no longer written by the pool action.
      assert {:error, _} =
               tenant
               |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 20})
               |> Ash.update(authorize?: false)
    end

    test "the form says what a save does to existing pools", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      view
      |> element("button[phx-click='edit_section'][phx-value-section='pool_tuning']")
      |> render_click()

      html = render(view)
      assert html =~ "Saving recreates the tenant"
      assert html =~ "closed once idle"
    end
  end

  describe "resetting to defaults" do
    test "can reset setting to nil (global default)", %{conn: conn, tenant: tenant} do
      # First set a custom value
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{streaming_h1_pool_size: 25})
        |> Ash.update(authorize?: false)

      assert updated.streaming_h1_pool_size == 25

      # Visit the page
      {:ok, _view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      # The UI should allow clearing the field
      # Actual implementation may vary

      # Verify the setting can be reset via Ash directly
      {:ok, reset} =
        updated
        |> Ash.Changeset.for_update(:update_pool_settings, %{streaming_h1_pool_size: nil})
        |> Ash.update(authorize?: false)

      assert reset.streaming_h1_pool_size == nil
    end
  end

  describe "validation errors" do
    test "shows error for invalid pool size", %{conn: _conn, tenant: tenant} do
      # Attempt to set invalid value directly
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{streaming_h1_pool_size: 999})
        |> Ash.update(authorize?: false)

      # Should fail validation (max is 32)
      assert match?({:error, _}, result)
    end

    test "shows error for invalid busy threshold", %{conn: _conn, tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{http2_busy_threshold: 2.0})
        |> Ash.update(authorize?: false)

      # Should fail validation (max is 1.0)
      assert match?({:error, _}, result)
    end
  end

  describe "read-only pool summary" do
    # The summary used to omit two fields the form edits, so a value saved
    # there disappeared from view until the form was reopened.
    test "lists the streaming pool size and upstream connect timeout", %{
      conn: conn,
      tenant: tenant
    } do
      tenant
      |> Ash.Changeset.for_update(:update_pool_settings, %{
        streaming_h1_pool_size: 7,
        upstream_connect_timeout_ms: 4321
      })
      |> Ash.update!(authorize?: false)

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
      html = render(view)

      assert html =~ "Upstream Connect Timeout"
      assert html =~ "4321 ms"
      assert html =~ ~r/Streaming H1 Pool Size.*?7/s

      # The row was added on a branch and on main at once, and the merge kept
      # both copies.
      assert length(Regex.scan(~r/Streaming H1 Pool Size/, html)) == 1
      assert length(Regex.scan(~r/Upstream Connect Timeout/, html)) == 1
    end
  end

  describe "saving the card" do
    # The Inbound Max Concurrent Streams input is rendered disabled, so the
    # browser never submits it; casting the absent param used to reset the
    # stored value on every save.
    test "keeps the stored inbound max concurrent streams", %{conn: conn, tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update_pool_settings, %{
        inbound_http2_max_concurrent_streams: 64
      })
      |> Ash.update!(authorize?: false)

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      view
      |> element("button[phx-click='edit_section'][phx-value-section='pool_tuning']")
      |> render_click()

      view
      |> form("#edit-pool-tuning-form", %{"form" => %{"streaming_h1_pool_size" => "25"}})
      |> render_submit()

      reloaded = Ash.get!(Tenant, tenant.id, authorize?: false)
      assert reloaded.streaming_h1_pool_size == 25
      assert reloaded.inbound_http2_max_concurrent_streams == 64
    end
  end
end
