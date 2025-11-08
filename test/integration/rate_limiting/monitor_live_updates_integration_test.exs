defmodule ReactiveProxy.Integration.RateLimiting.MonitorLiveUpdatesIntegrationTest do
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ReactiveProxy.Accounts.{Tenant, User, UserTenantMembership}
  alias ReactiveProxy.RateLimiting.RateLimitManager

  @moduletag :integration

  setup do
    {:ok, tenant} =
      Tenant.create(%{
        name: "Monitor Live Tenant #{System.unique_integer([:positive])}",
        rate_limit_enabled: true,
        rate_limit_http_per_second: 100,
        rate_limit_http_per_minute: 1000
      })

    user =
      Ash.create!(
        User,
        %{
          email: "monitor#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123")
        },
        authorize?: false
      )

    {:ok, _membership} =
      UserTenantMembership.create(%{
        user_id: user.id,
        tenant_id: tenant.id,
        role: :tenant_admin
      })

    conn = log_in_user(build_conn(), user)

    %{conn: conn, tenant: tenant, user: user}
  end

  describe "Scenario 8: Live monitor system statistics" do
    @tag :skip
    test "displays real-time counter values", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/monitor")

      # Increment counter
      for _ <- 1..45 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Wait for StreamBuffer batch
      Process.sleep(600)

      # Should show updated value
      html = render(view)
      assert html =~ "45" or html =~ "45/100"
    end

    @tag :skip
    test "highlights exceeded limits in red", %{conn: conn, tenant: tenant} do
      # Exceed limit
      for _ <- 1..150 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      RateLimitManager.set_mode(tenant.id, :http, :passthrough, "100/second exceeded")

      {:ok, view, _html} = live(conn, "/monitor")

      # Should have red/warning styling
      html = render(view)

      assert html =~ "text-red" or html =~ "text-error" or html =~ "bg-red" or
               html =~ "exceeded"
    end

    @tag :skip
    test "shows remaining capacity for limits not exceeded", %{conn: conn, tenant: tenant} do
      # Partially fill counter
      for _ <- 1..45 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      {:ok, view, _html} = live(conn, "/monitor")

      html = render(view)
      # Should show 45/100 (55 remaining)
      assert html =~ "45" and html =~ "100"
    end

    @tag :skip
    test "updates in real-time as traffic flows", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/monitor")

      initial_html = render(view)

      # Increment counter
      for _ <- 1..10 do
        RateLimitManager.increment_counter(tenant.id, :http, :second)
      end

      # Wait for update
      Process.sleep(600)

      updated_html = render(view)

      # HTML should have changed
      assert initial_html != updated_html
    end
  end

  defp log_in_user(conn, user) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user.id)
  end
end
