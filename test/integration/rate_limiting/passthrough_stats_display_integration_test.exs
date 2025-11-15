defmodule ReactiveProxy.Integration.RateLimiting.PassthroughStatsDisplayIntegrationTest do
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ReactiveProxy.Accounts.{Tenant, User, UserTenantMembership}
  alias ReactiveProxy.Proxy.PassthroughStats

  @moduletag :integration

  setup do
    {:ok, tenant} =
      Tenant.create(%{
        name: "Passthrough Stats Tenant #{System.unique_integer([:positive])}",
        rate_limit_enabled: true,
        rate_limit_http_per_second: 10
      })

    user =
      Ash.create!(
        User,
        %{
          email: "passthrough#{System.unique_integer([:positive])}@example.com",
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

  describe "Scenario 7: Passthrough stats display" do
    @tag :skip
    test "rate-limited traffic visible with status indicator", %{conn: conn, tenant: tenant} do
      # Create passthrough stat with rate-limited reason
      {:ok, _stat} =
        PassthroughStats.create(%{
          tenant_id: tenant.id,
          period_start: DateTime.utc_now(),
          period_end: DateTime.add(DateTime.utc_now(), 3600),
          stats_type: "http",
          reason: "rate_limited_http",
          rate_limit_window: "10/second",
          request_count: 15
        })

      {:ok, view, _html} = live(conn, "/passthrough")

      # Should show rate-limited status
      html = render(view)
      assert html =~ "rate" or html =~ "limited" or html =~ "Rate Limited"
    end

    @tag :skip
    test "visually distinct from normal passthrough traffic", %{conn: conn, tenant: tenant} do
      # Create normal passthrough stat (ignored host)
      {:ok, _normal_stat} =
        PassthroughStats.create(%{
          tenant_id: tenant.id,
          period_start: DateTime.utc_now(),
          period_end: DateTime.add(DateTime.utc_now(), 3600),
          stats_type: "http",
          reason: "ignored_host",
          request_count: 10
        })

      # Create rate-limited stat
      {:ok, _rate_limited_stat} =
        PassthroughStats.create(%{
          tenant_id: tenant.id,
          period_start: DateTime.utc_now(),
          period_end: DateTime.add(DateTime.utc_now(), 3600),
          stats_type: "http",
          reason: "rate_limited_http",
          rate_limit_window: "100/second",
          request_count: 150
        })

      {:ok, view, _html} = live(conn, "/passthrough")

      # TODO: Verify visual distinction (different colors, badges, etc.)
      assert has_element?(view, "[data-reason='rate_limited_http']") or
               has_element?(view, ".rate-limited")
    end
  end

  describe "Scenario 7a: Filtering rate-limited traffic" do
    @tag :skip
    test "filter shows only rate-limited traffic", %{conn: conn, tenant: tenant} do
      # Create mixed stats
      {:ok, _normal} =
        PassthroughStats.create(%{
          tenant_id: tenant.id,
          period_start: DateTime.utc_now(),
          period_end: DateTime.add(DateTime.utc_now(), 3600),
          stats_type: "http",
          reason: "ignored_host",
          request_count: 5
        })

      {:ok, _rate_limited} =
        PassthroughStats.create(%{
          tenant_id: tenant.id,
          period_start: DateTime.utc_now(),
          period_end: DateTime.add(DateTime.utc_now(), 3600),
          stats_type: "http",
          reason: "rate_limited_http",
          rate_limit_window: "10/second",
          request_count: 15
        })

      {:ok, view, _html} = live(conn, "/passthrough")

      # Apply filter
      view
      |> element("#rate-limited-filter")
      |> render_click()

      # Should only show rate-limited entries
      html = render(view)
      assert html =~ "rate_limited" or html =~ "Rate Limited"
      refute html =~ "ignored_host"
    end

    @tag :skip
    test "shows which specific limit was exceeded", %{conn: conn, tenant: tenant} do
      {:ok, _stat} =
        PassthroughStats.create(%{
          tenant_id: tenant.id,
          period_start: DateTime.utc_now(),
          period_end: DateTime.add(DateTime.utc_now(), 3600),
          stats_type: "http",
          reason: "rate_limited_http",
          rate_limit_window: "100/second",
          request_count: 150
        })

      {:ok, view, _html} = live(conn, "/passthrough")

      html = render(view)
      assert html =~ "100/second" or (html =~ "100" and html =~ "second")
    end
  end

  defp log_in_user(conn, user) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user.id)
  end
end
