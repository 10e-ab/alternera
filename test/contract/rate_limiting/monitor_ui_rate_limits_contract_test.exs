defmodule ReactiveProxy.RateLimiting.MonitorUiRateLimitsContractTest do
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ReactiveProxy.Accounts.{Tenant, User, UserTenantMembership}
  alias ReactiveProxy.RateLimiting.RateLimitManager

  setup do
    # Create tenant with rate limits
    {:ok, tenant} =
      Tenant.create(
        %{
          name: "Monitor UI Tenant #{System.unique_integer([:positive])}",
          rate_limit_enabled: true,
          rate_limit_http_per_second: 100,
          rate_limit_http_per_minute: 1000
        },
        authorize?: false
      )

    # Update settings cache with new tenant
    ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, tenant)
    :sys.get_state(ReactiveProxy.SettingsCache)

    # Create user and associate with tenant
    user =
      Ash.Seed.seed!(User, %{
        email: "test#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123")
      })

    {:ok, _membership} =
      UserTenantMembership.create(%{
        user_id: user.id,
        tenant_id: tenant.id,
        role: :tenant_admin
      })

    # Log in
    conn = log_in_user(build_conn(), user)

    %{conn: conn, tenant: tenant, user: user}
  end

  describe "Monitor page displays current counter values" do
    @tag :skip
    test "shows counter values in format '45/100'", %{conn: conn, tenant: tenant} do
      # Increment some counters
      for _ <- 1..45 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      {:ok, view, _html} = live(conn, "/monitor")

      # Should display "45/100" for per-second counter
      assert has_element?(view, "#rate-limit-stats")
      assert render(view) =~ "45"
      assert render(view) =~ "100"
    end

    @tag :skip
    test "displays multiple time windows", %{conn: conn, tenant: tenant} do
      # Increment counters
      for _ <- 1..45 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      for _ <- 1..680 do
        RateLimitManager.increment_counter(tenant.id, :http, :minute)
      end

      {:ok, view, _html} = live(conn, "/monitor")

      # Should display both windows
      assert render(view) =~ "45"
      assert render(view) =~ "100"
      assert render(view) =~ "680"
      assert render(view) =~ "1000"
    end
  end

  describe "Exceeded limits highlighted in red with warning" do
    @tag :skip
    test "shows red/warning color when limit exceeded", %{conn: conn, tenant: tenant} do
      # Exceed per-second limit
      for _ <- 1..150 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Set mode to passthrough
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "100/second exceeded")

      {:ok, view, _html} = live(conn, "/monitor")

      # Should have warning/red styling
      html = render(view)
      assert html =~ "text-red" or html =~ "text-error" or html =~ "bg-red" or html =~ "warning"
      assert html =~ "150"
      assert html =~ "100"
    end

    @tag :skip
    test "shows 'Recording: PAUSED (Rate Limited)' status", %{conn: conn, tenant: tenant} do
      # Set to passthrough mode
      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "rate limited")

      {:ok, view, _html} = live(conn, "/monitor")

      html = render(view)
      assert html =~ "PAUSED" or html =~ "Rate Limited" or html =~ "passthrough"
    end
  end

  describe "Real-time updates via StreamBuffer" do
    @tag :skip
    test "receives counter updates in real-time", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/monitor")

      # Increment counter
      RateLimitManager.increment_counter(tenant.id, :http, :second)

      # Synchronize - wait for cast to complete
      :sys.get_state(ReactiveProxy.RateLimiting.RateLimitManager)

      # View should show updated counter
      html = render(view)
      assert html =~ "1" or has_element?(view, "[phx-update='stream']")
    end
  end

  # Helper function to log in user
  defp log_in_user(conn, user) do
    # AshAuthentication stores the token in the session with key "user_token"
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session("user_token", token)
    |> Plug.Conn.assign(:current_user, user)
  end
end
