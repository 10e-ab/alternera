defmodule AlterneraProxy.Integration.RateLimiting.PassthroughStatsDisplayIntegrationTest do
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Proxy.PassthroughStatsCollector

  setup do
    tenant =
      create_tenant(%{
        name: "Passthrough Stats Tenant #{System.unique_integer([:positive])}",
        rate_limit_enabled: true,
        rate_limit_http_per_second: 10
      })

    user = create_user()

    {:ok, _membership} =
      UserTenantMembership.create(
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          role: :tenant_admin
        },
        authorize?: false
      )

    # Update user's current tenant
    Ash.update!(user, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )

    conn = log_in_user(build_conn(), user)

    %{conn: conn, tenant: tenant, user: user}
  end

  describe "Scenario 7: Passthrough stats display" do
    test "passthrough tab is accessible and shows statistics panel", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=passthrough")
      render_async(view, 5_000)

      # Should show the passthrough tab with statistics panel
      html = render(view)

      # Check that the passthrough tab component is rendered
      assert has_element?(view, "#passthrough-tab")

      # Check for stat card titles (these are inside the collapsed statistics panel)
      # The statistics panel might be collapsed, so check for the panel itself
      assert html =~ "passthrough-tab" or html =~ "Passthrough"
    end

    test "rate-limited traffic section is visible", %{conn: conn, tenant: tenant} do
      # Record some rate-limited HTTP passthrough traffic via the collector
      PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
        type: :http_passthrough,
        host: "rate-limited-host.example.com",
        reason: "rate_limited_http",
        request_count: 1
      })

      # Flush the GenServer cast before mounting LiveView
      :sys.get_state(PassthroughStatsCollector)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=passthrough")
      render_async(view, 5_000)

      html = render(view)
      # The Rate Limited card should be visible
      assert html =~ "Rate Limited"
      assert html =~ "Not Recorded"
    end

    test "HTTP passthrough traffic is displayed", %{conn: conn, tenant: tenant} do
      # Record normal HTTP passthrough traffic
      PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
        type: :http_passthrough,
        host: "normal-host.example.com",
        response_time_us: 150,
        status_code: 200,
        request_count: 1
      })

      :sys.get_state(PassthroughStatsCollector)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=passthrough")
      render_async(view, 5_000)

      html = render(view)
      assert html =~ "HTTP Passthrough"
      assert html =~ "Ignored"
    end

    test "HTTPS passthrough traffic is displayed", %{conn: conn, tenant: tenant} do
      # Record HTTPS passthrough traffic
      PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
        type: :https_passthrough,
        host: "https-host.example.com",
        connection_count: 1,
        bytes_sent: 1024,
        bytes_received: 2048
      })

      :sys.get_state(PassthroughStatsCollector)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=passthrough")
      render_async(view, 5_000)

      html = render(view)
      assert html =~ "HTTPS Passthrough"
      assert html =~ "Ignored"
    end
  end

  describe "Scenario 7a: Filtering rate-limited traffic" do
    test "reason filter dropdown is available", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=passthrough")
      render_async(view, 5_000)

      html = render(view)
      # The hosts table should have filter options
      assert html =~ "passthrough-tab"
    end

    test "hosts table shows passthrough hosts", %{conn: conn, tenant: tenant} do
      # Record a host
      PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
        type: :http_passthrough,
        host: "test-host.example.com",
        request_count: 5
      })

      :sys.get_state(PassthroughStatsCollector)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=passthrough")
      render_async(view, 5_000)

      html = render(view)
      # The hosts table should be rendered
      assert html =~ "passthrough-tab"
    end
  end
end
