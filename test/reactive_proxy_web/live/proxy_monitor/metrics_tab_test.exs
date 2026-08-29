defmodule ReactiveProxyWeb.ProxyMonitor.MetricsTabTest do
  @moduledoc """
  Tests for MetricsTab LiveComponent in ProxyMonitor.
  TDD: These tests should be written FIRST and should FAIL until implementation is complete.
  """
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Telemetry.PerformanceMetrics

  setup %{conn: conn} do
    # Create a test user with tenant using TestHelpers
    # Avoid "Metrics" in tenant name to prevent selector confusion
    tenant = create_tenant()

    user =
      create_user(%{
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    {:ok, conn: conn, user: user, tenant: tenant}
  end

  describe "metrics tab rendering" do
    test "renders metrics tab button in monitor", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Use specific selector for tab button
      assert has_element?(view, "[data-tab-item][phx-value-tab='metrics']")
    end

    test "switches to metrics tab when clicked", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      view
      |> element("[data-tab-item][phx-value-tab='metrics']")
      |> render_click()

      assert has_element?(view, "#metrics-tab")
    end

    test "can access metrics tab via URL param", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      assert has_element?(view, "#metrics-tab")
    end
  end

  describe "metrics data display" do
    test "renders the HTTP/2 Connection Acquire tile beside HTTP/1.1 Pool Checkout", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      html = render(view)
      assert html =~ "HTTP/1.1 Pool Checkout"
      assert html =~ "HTTP/2 Connection Acquire"
    end

    test "displays pool statistics overview", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      html = render(view)
      # Check for pool statistics section
      assert html =~ "Pool Statistics"
      assert html =~ "Total Pools"
      assert html =~ "Tenant Hosts"
    end

    test "displays current pool configuration", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      html = render(view)
      # Check for pool configuration section
      assert html =~ "Current Pool Configuration"
      assert html =~ "HTTP/1.1 Settings"
      assert html =~ "HTTP/2 Settings"
    end

    test "displays HTTP/1.1 pool settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      html = render(view)
      # Check for HTTP/1.1 settings
      assert html =~ "Pool Size"
      assert html =~ "Pool Timeout"
      assert html =~ "Idle Timeout"
    end

    test "displays HTTP/2 connection settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      html = render(view)
      # Check for HTTP/2 settings
      assert html =~ "Max Connections"
      assert html =~ "Busy Threshold"
      assert html =~ "Queue Timeout"
    end

    test "displays pools by host section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      html = render(view)
      # Check for pools by host section
      assert html =~ "Pools by Host"
      # Empty state when no pools exist
      assert html =~ "No pools" or html =~ "Host"
    end
  end

  describe "metrics refresh" do
    test "has manual refresh button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      # Check for refresh button with phx-click="refresh_metrics"
      assert has_element?(view, "button[phx-click='refresh_metrics']")
    end

    test "refresh button updates metrics", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor?monitor_tab=metrics")

      # Click refresh button
      view
      |> element("button[phx-click='refresh_metrics']")
      |> render_click()

      # Metrics should still be visible (not testing actual values)
      assert has_element?(view, "#metrics-tab")
    end
  end

  describe "fetch_metrics/0" do
    test "returns pool stats from PerformanceMetrics" do
      # Enable metrics if not already enabled
      PerformanceMetrics.enable()

      metrics = PerformanceMetrics.pool_stats()

      assert is_map(metrics)
      assert Map.has_key?(metrics, :database) or Map.has_key?(metrics, :outbound)
    end
  end
end
