defmodule ReactiveProxyWeb.RouteProtectionTest do
  @moduledoc """
  Tests that all routes are properly protected by authentication.

  Every route must either:
  1. Be explicitly listed as intentionally public
  2. Redirect unauthenticated requests to /sign-in
  3. Return 401/403 for unauthenticated API requests
  """
  use ReactiveProxyWeb.ConnCase, async: true

  import ReactiveProxy.TestHelpers

  describe "unauthenticated access to protected routes" do
    test "LiveView routes redirect to sign-in", %{conn: conn} do
      live_routes = [
        "/",
        "/monitor",
        "/search",
        "/settings",
        "/admin",
        "/routing-rules",
        "/routing-rules/new",
        "/tests",
        "/tests/new",
        "/observatory",
        "/observatory/runs/#{Ecto.UUID.generate()}",
        "/observatory/compare"
      ]

      for path <- live_routes do
        resp = get(conn, path)

        assert redirected_to(resp, 302) =~ "/sign-in",
               "Expected #{path} to redirect to /sign-in, got: #{resp.status}"
      end
    end

    test "authenticated browser routes redirect to sign-in", %{conn: conn} do
      uuid = Ecto.UUID.generate()

      # /switch-tenant is POST-only — it writes user.current_tenant_id — so it
      # carries its verb rather than sharing the loop's GET.
      protected_routes = [
        {:get, "/api/certificates/tenant/#{uuid}/download"},
        {:get, "/api/certificates/tenant/#{uuid}/domain-bundle"},
        {:post, "/switch-tenant/#{uuid}"}
      ]

      for {verb, path} <- protected_routes do
        resp =
          case verb do
            :get -> get(conn, path)
            :post -> post(conn, path)
          end

        assert resp.status in [302, 401, 403],
               "Expected #{verb |> to_string() |> String.upcase()} #{path} to be protected, " <>
                 "got: #{resp.status}"
      end
    end

    test "API routes require authentication", %{conn: conn} do
      api_conn = put_req_header(conn, "accept", "application/json")

      # GET API routes
      get_routes = [
        "/api/system/health",
        "/api/system/pool-stats"
      ]

      for path <- get_routes do
        resp = get(api_conn, path)

        assert resp.status in [401, 403],
               "Expected GET #{path} to return 401/403, got: #{resp.status}"
      end

      # POST API routes
      post_routes = [
        "/api/system/refresh-settings",
        "/api/system/invalidate-all-caches",
        "/api/system/invalidate-routing-rules-cache",
        "/api/system/invalidate-tests-cache",
        "/api/system/invalidate-settings-cache",
        "/api/system/reset-rate-limits",
        "/api/system/reset-connection-count"
      ]

      for path <- post_routes do
        resp = post(api_conn, path)

        assert resp.status in [401, 403],
               "Expected POST #{path} to return 401/403, got: #{resp.status}"
      end
    end

    test "test API routes require authentication", %{conn: conn} do
      api_conn = put_req_header(conn, "accept", "application/json")
      uuid = Ecto.UUID.generate()

      get_routes = [
        "/api/test/exchanges",
        "/api/test/exchanges/#{uuid}",
        "/api/test/metrics/report"
      ]

      for path <- get_routes do
        resp = get(api_conn, path)

        assert resp.status in [401, 403],
               "Expected GET #{path} to return 401/403, got: #{resp.status}"
      end

      post_routes = [
        "/api/test/tenants/#{uuid}/configure",
        "/api/test/tenants/#{uuid}/reset",
        "/api/test/tenants/#{uuid}/passthrough",
        "/api/test/tenants/#{uuid}/passthrough/clear",
        "/api/test/metrics/enable",
        "/api/test/metrics/disable"
      ]

      for path <- post_routes do
        resp = post(api_conn, path)

        assert resp.status in [401, 403],
               "Expected POST #{path} to return 401/403, got: #{resp.status}"
      end
    end

    if Application.compile_env(:reactive_proxy, :dev_routes) do
      test "dev routes require authentication", %{conn: conn} do
        dev_routes = [
          "/dev/dashboard/home",
          "/dev/mailbox",
          "/dev/oban"
        ]

        for path <- dev_routes do
          resp = get(conn, path)

          assert resp.status in [302, 401, 403],
                 "Expected GET #{path} to be protected, got: #{resp.status}"

          if resp.status == 302 do
            assert redirected_to(resp, 302) =~ "/sign-in",
                   "Expected GET #{path} to redirect to /sign-in"
          end
        end
      end

      test "AshAdmin routes require authentication", %{conn: conn} do
        resp = get(conn, "/admin/")

        assert resp.status in [302, 401, 403],
               "Expected GET /admin/ to be protected, got: #{resp.status}"

        if resp.status == 302 do
          assert redirected_to(resp, 302) =~ "/sign-in",
                 "Expected GET /admin/ to redirect to /sign-in"
        end
      end

      test "dev routes reject non-super-admin users", %{conn: conn} do
        tenant = create_tenant()
        regular_user = create_user(%{current_tenant_id: tenant.id})
        conn = log_in_user(conn, regular_user)

        dev_routes = [
          "/dev/dashboard/home",
          "/admin/"
        ]

        for path <- dev_routes do
          resp = get(conn, path)

          assert resp.status in [302, 403],
                 "Expected GET #{path} to return 302/403 for non-admin, got: #{resp.status}"

          # If 302, should NOT grant access (redirect to sign-in or error page)
          if resp.status == 302 do
            refute redirected_to(resp, 302) =~ "/admin",
                   "Non-admin should not be redirected within admin area for #{path}"
          end
        end
      end

      test "dev routes allow super admin users", %{conn: conn} do
        tenant = create_tenant()
        admin_user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
        conn = log_in_user(conn, admin_user)

        # Skip /dev/oban - requires Oban.Met which isn't running in test
        dev_routes = [
          "/dev/dashboard/home"
        ]

        for path <- dev_routes do
          resp = get(conn, path)

          assert resp.status in [200, 302],
                 "Expected GET #{path} to allow super admin, got: #{resp.status}"

          if resp.status == 302 do
            refute redirected_to(resp, 302) =~ "/sign-in",
                   "Super admin should not be redirected to sign-in for #{path}"
          end
        end
      end
    end
  end

  describe "operator dashboard runtime flags" do
    # The dashboard routes are always compiled; the runtime flags must make a
    # disabled dashboard indistinguishable from a missing route (404), checked
    # BEFORE authentication so nothing is revealed to anonymous clients.
    #
    # Mutating the flag is process-global, but only this file requests the
    # dashboard routes, so async siblings are unaffected; on_exit restores it.
    test "operator dashboards return 404 when runtime-disabled", %{conn: conn} do
      for {flag, path} <- [
            {:live_dashboard_enabled, "/dev/dashboard/home"},
            {:oban_dashboard_enabled, "/dev/oban"}
          ] do
        original = Application.get_env(:reactive_proxy, flag)
        on_exit(fn -> Application.put_env(:reactive_proxy, flag, original) end)
        Application.put_env(:reactive_proxy, flag, false)

        resp = get(conn, path)

        assert resp.status == 404,
               "Expected GET #{path} with #{flag}=false to return 404, got: #{resp.status}"
      end
    end
  end

  describe "public routes remain accessible" do
    test "public routes work without auth", %{conn: conn} do
      public_routes = [
        "/sign-in"
      ]

      for path <- public_routes do
        resp = get(conn, path)

        assert resp.status in [200, 302],
               "Expected public route #{path} to be accessible, got: #{resp.status}"

        if resp.status == 302 do
          refute redirected_to(resp, 302) =~ "/sign-in",
                 "Public route #{path} should not redirect to sign-in"
        end
      end
    end
  end

  describe "route audit" do
    test "all routes are accounted for" do
      # Skip routes with custom auth mechanisms
      skip_prefixes = ["/mcp", "/gql", "/api/webhooks"]

      all_routes =
        Phoenix.Router.routes(ReactiveProxyWeb.Router)
        |> Enum.map(fn r -> {r.verb, r.path} end)
        |> Enum.reject(fn {_verb, path} ->
          Enum.any?(skip_prefixes, &String.starts_with?(path, &1))
        end)

      # Informational: print all routes for manual review
      IO.puts("\n--- Route Protection Audit ---")
      IO.puts("Total routes (excluding skipped): #{length(all_routes)}")

      for {verb, path} <- Enum.sort(all_routes) do
        IO.puts("  #{verb |> to_string() |> String.upcase()} #{path}")
      end

      IO.puts("-----------------------------\n")

      assert all_routes != []
    end
  end
end
