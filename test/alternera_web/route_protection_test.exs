defmodule AlterneraWeb.RouteProtectionTest do
  @moduledoc """
  Classifies every route the router exposes, and exercises the classification.

  The tables below are the single source: each `{verb, path}` is written
  exactly as `Phoenix.Router.routes/1` reports it, so "every route is
  classified" can diff the router against them. A route added to the router
  and not classified here fails that test by name — the audit is not
  informational, it is the gate.

  The other tests fire a real anonymous request at every entry, so a route
  cannot be parked in a table it does not actually behave like.

    * `@sign_in_routes` — browser surface: anonymous is redirected to /sign-in
    * `@api_routes`     — JSON surface: anonymous gets 401/403
    * `@public_routes`  — deliberately served to anonymous clients
    * `@open_routes`    — not session-gated; the answer depends on the payload
      or on installation state, so only "not refused as unauthenticated" holds
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  # Only compiled when :dev_routes is set (config/test.exs sets it).
  @dev_only_sign_in_routes (if Application.compile_env(:alternera, :dev_routes) do
                              [
                                {:*, "/dev/mailbox"},
                                {:get, "/admin/*route"}
                              ]
                            else
                              []
                            end)

  @sign_in_routes [
                    # A guest's pages (plan 072 phase 9), behind GuestAuth
                    # :guest_required
                    {:get, "/guest"},
                    {:get, "/guest/systems/:key"},
                    {:get, "/guest/clients/:id"},
                    {:get, "/guest/requests"},
                    {:get, "/guest/requests/new"},
                    {:get, "/guest/requests/:id"},
                    {:get, "/guest/sign-in"},
                    {:get, "/guest/mail"},
                    {:get, "/guest/turned-off"},
                    {:get, "/turned-off/:feature"},
                    # LiveViews behind LiveUserAuth :live_user_required
                    {:get, "/"},
                    {:get, "/monitor"},
                    {:get, "/search"},
                    {:get, "/exchanges/:id"},
                    {:get, "/exchanges/:id/trace"},
                    {:get, "/exchanges/:id/pipelines"},
                    {:get, "/exchanges/:id/compare"},
                    {:get, "/exchanges/:id/compare-many"},
                    {:get, "/tests/executions/:id"},
                    {:get, "/pipelines/releases/compare"},
                    {:get, "/pipelines/schemas/:id/history"},
                    {:get, "/pipelines/apis/:id/history"},
                    {:get, "/clients/:id"},
                    {:get, "/reverse-sites/:id"},
                    {:get, "/pipelines/triggers/:id"},
                    {:get, "/pipelines/schemas/:id"},
                    {:get, "/pipelines/examples/:id"},
                    {:get, "/pipelines/apis/:id"},
                    {:get, "/pipelines/tests/:id"},
                    {:get, "/replay/:id"},
                    {:get, "/replay/:source/:id"},
                    {:get, "/resources/items/:owner/:id"},
                    {:get, "/settings"},
                    {:get, "/admin"},
                    {:get, "/tenants/:id"},
                    {:get, "/users/:id"},
                    {:get, "/pipelines"},
                    {:get, "/pipelines/:id/flow"},
                    {:get, "/pipelines/apis/:id/docs"},
                    {:get, "/resources"},
                    {:get, "/resources/:resource"},
                    {:get, "/resources/:package/pages/:page"},
                    {:get, "/systems"},
                    {:get, "/systems/:id"},
                    {:get, "/people"},
                    {:get, "/quantum-readiness"},
                    {:get, "/home"},
                    {:get, "/people/:id"},
                    {:get, "/migrations"},
                    {:get, "/migrations/:id"},
                    {:get, "/specs"},
                    {:get, "/specs/:id"},
                    {:get, "/work"},
                    {:get, "/alerts"},
                    {:get, "/alerts/rules"},
                    {:get, "/alerts/kb"},
                    {:get, "/alerts/kb/new"},
                    {:get, "/alerts/kb/:id"},
                    {:get, "/alerts/:id"},
                    {:get, "/requests/new"},
                    {:get, "/requests/types"},
                    {:get, "/requests/types/:id"},
                    {:get, "/requests/:id"},
                    {:get, "/documents/:id"},
                    {:get, "/import"},
                    {:get, "/export"},
                    {:get, "/tests"},
                    {:get, "/tests/new"},
                    {:get, "/tests/simulations/:id"},
                    {:get, "/tests/simulations/:id/runs/:run_id"},
                    {:get, "/tests/:id/edit"},
                    {:get, "/tests/:id/history"},
                    {:get, "/observatory"},
                    {:get, "/observatory/runs/:id"},
                    {:get, "/observatory/compare"},
                    {:get, "/docs"},
                    {:get, "/database-outage"},
                    {:get, "/docs/:slug"},
                    # Signed-in but deliberately outside the must_change_password
                    # gate (LiveUserAuth :live_password_change)
                    {:get, "/change-password"},
                    # Controllers in the :browser_authenticated pipeline.
                    # NOTE: /api/certificates/endpoint/download is commented in
                    # the router as a public PEM for client pinning, but it sits
                    # in the authenticated scope — session-gated in fact.
                    {:get, "/api/certificates/endpoint/download"},
                    {:get, "/pictures/:owner/:id/:digest"},
                    {:get, "/api/certificates/tenant/:id/download"},
                    {:get, "/api/certificates/tenant/:tenant_id/all-bundle"},
                    {:get, "/api/certificates/tenant/:tenant_id/domain-bundle"},
                    {:get, "/api/certificates/tenant/:tenant_id/domain/:domain"},
                    {:get, "/api/certificates/tenant/:tenant_id/cert/:cert_id/bundle"},
                    {:get, "/tests/:id/response-body"},
                    # A resource's records as CSV (spec 069)
                    {:get, "/resources/:resource/export.csv"},
                    {:get, "/requests/:id/markdown"},
                    {:get, "/documents/:id/download"},
                    {:get, "/assistant/attachments/:id"},
                    {:post, "/switch-tenant/:tenant_id"},
                    # Moved page: redirects to its new address (MovedPageController)
                    {:get, "/stores"},
                    # Browser export downloads (session auth, not API key)
                    {:get, "/export/all"},
                    {:get, "/export/tests"},
                    {:get, "/export/tests/:id"},
                    {:get, "/export/pipelines"},
                    {:get, "/export/pipelines/:id"},
                    {:get, "/export/settings"},
                    {:post, "/export/selection"},
                    # Operator dashboards (:browser_operator, behind the runtime
                    # kill switches — see the 404 test below)
                    {:get, "/dev/dashboard"},
                    {:get, "/dev/dashboard/:page"},
                    {:get, "/dev/dashboard/:node/:page"},
                    {:get, "/dev/dashboard/css-:md5"},
                    {:get, "/dev/dashboard/js-:md5"},
                    {:get, "/dev/oban"},
                    {:get, "/dev/oban/:page"},
                    {:get, "/dev/oban/:page/:id"},
                    {:get, "/dev/oban/css-:md5"},
                    {:get, "/dev/oban/js-:md5"},
                    {:get, "/dev/oban/fonts/inter-:md5"}
                  ] ++ @dev_only_sign_in_routes

  @api_routes [
    # Catch-all JSON:API and MCP forwards
    {:*, "/api"},
    {:*, "/api/json"},
    {:*, "/mcp"},
    # Bearer-token health endpoint (fails closed when the token is unset)
    {:get, "/health"},
    # System API (:tenant_api — API key)
    {:get, "/api/system/health"},
    {:get, "/api/system/pool-stats"},
    {:get, "/api/system/tenant-connection-stats/:tenant_id"},
    {:patch, "/api/system/tenants/:id"},
    {:post, "/api/system/refresh-settings"},
    {:post, "/api/system/invalidate-pipelines-cache"},
    {:post, "/api/system/invalidate-tests-cache"},
    {:post, "/api/system/invalidate-all-caches"},
    {:post, "/api/system/invalidate-settings-cache"},
    {:post, "/api/system/reset-rate-limits"},
    {:post, "/api/system/reset-connection-count"},
    # Export/import API
    {:get, "/api/tenants/:tenant_id/export"},
    {:get, "/api/tenants/:tenant_id/tests/export"},
    {:get, "/api/tenants/:tenant_id/tests/:id/export"},
    {:get, "/api/tenants/:tenant_id/pipelines/export"},
    {:get, "/api/tenants/:tenant_id/pipelines/:id/export"},
    {:get, "/api/tenants/:tenant_id/settings/export"},
    {:get, "/api/tenants/:tenant_id/recipes/:id/export"},
    {:get, "/api/tenants/:tenant_id/schemas/:id/export"},
    {:get, "/api/tenants/:tenant_id/api-definitions/:id/export"},
    {:get, "/api/tenants/:tenant_id/specs/:id/export"},
    {:get, "/api/tenants/:tenant_id/requests/:id/export"},
    {:get, "/api/tenants/:tenant_id/systems/:id/export"},
    {:get, "/api/tenants/:tenant_id/people/:id/export"},
    {:post, "/api/tenants/:tenant_id/export/selection"},
    {:get, "/api/tenants/:tenant_id/import/groups"},
    {:post, "/api/tenants/:tenant_id/import/validate"},
    {:post, "/api/tenants/:tenant_id/import/apply"},
    # Setup API for the command-line client (:tenant_api — API key)
    {:post, "/api/admin/tenants"},
    {:post, "/api/admin/users"},
    {:get, "/api/admin/users"},
    {:post, "/api/admin/api-keys"},
    {:get, "/api/admin/api-keys"},
    {:get, "/api/tenants/:tenant_id/members"},
    {:put, "/api/tenants/:tenant_id/members/:email"},
    {:delete, "/api/tenants/:tenant_id/members/:email"},
    # Remote system-testing API (also gated on test_mode_enabled)
    {:get, "/api/test/exchanges"},
    {:get, "/api/test/exchanges/:id"},
    {:get, "/api/test/metrics/report"},
    {:get, "/api/test/rate-limiting/stats"},
    {:get, "/api/test/pipelines/compilation-status"},
    {:get, "/api/test/pipelines/engine-stats"},
    {:get, "/api/test/pipelines/evaluation-mode"},
    {:get, "/api/test/pipeline-executions"},
    {:get, "/api/test/tenants/:id/ca"},
    {:post, "/api/test/tenants/:id/configure"},
    {:post, "/api/test/tenants/:id/reset"},
    {:post, "/api/test/tenants/:id/passthrough"},
    {:post, "/api/test/tenants/:id/passthrough/clear"},
    {:post, "/api/test/tenants/:id/test-identities"},
    {:post, "/api/test/tenants/:id/test-client-certs"},
    {:post, "/api/test/metrics/enable"},
    {:post, "/api/test/metrics/disable"},
    {:post, "/api/test/pipelines/compile-and-activate"},
    {:post, "/api/test/pipelines/deactivate-compiled"},
    {:post, "/api/test/auth/clear-rate-limit"},
    {:post, "/api/test/auth/invalidate-client-cache"},
    {:post, "/api/test/auth/force-refresh-ip-cache"},
    {:post, "/api/test/rate-limiting/pause"},
    {:post, "/api/test/rate-limiting/resume"},
    {:post, "/api/test/passthrough-stats/flush"},
    # Webhook: the :api pipeline authenticates first, the scenario token in
    # the path is only resolved inside the caller's tenants afterwards
    {:post, "/api/webhooks/scenarios/:token"}
  ]

  @public_routes [
    # Authentication pages and the sign-out endpoints
    {:get, "/sign-in"},
    {:get, "/reset"},
    {:get, "/password-reset/:token"},
    {:get, "/confirm_new_user/:token"},
    {:get, "/confirm_change/:token"},
    # A guest's invitation and the sign-in link's one-button page: the token
    # in the path is the proof, and a bad one gets a page that says so
    {:get, "/welcome/:token"},
    {:get, "/sign-in/link/:token"},
    {:get, "/sign-out"},
    {:delete, "/sign-out"},
    # Load-balancer readiness probe: no pipeline, no DB, no session
    {:get, "/up"},
    # A tenant's client-identity-token key set: public keys for upstreams, no
    # session, outside every pipeline
    {:get, "/.well-known/alternera/:tenant_id/jwks.json"},
    # API documentation (:swagger_ui, :api_public)
    {:get, "/api/json/swaggerui"},
    {:*, "/api/json/open_api"}
  ]

  @open_routes [
    # AshAuthentication's own callback forward. /auth itself has no handler
    # (404); the strategy routes live underneath it.
    {:*, "/auth"},
    # First-run setup is deliberately unauthenticated (LiveUserAuth
    # :live_no_user). Once the installation is claimed it redirects to
    # /sign-in, so the reachable answer depends on installation state.
    {:get, "/setup"},
    # Ends a sign-in made while the database is away: the code the sign-in
    # page gave is the payload, and without one it leads back to /sign-in.
    {:post, "/sign-in/offline"},
    # A tenant's token endpoint: clients call it with no session, and their
    # credentials are in the form (TokenController). An empty anonymous
    # request is answered 400 invalid_request, never 401 or 403.
    {:post, "/oauth/:tenant_id/token"},
    # Mail handed on by a mail server: the shared secret is a header, not a
    # session (MailInboundController); without it the answer is 400.
    {:post, "/api/mail/inbound"},
    # The command-line client's sign-in: an email and password for an API
    # key (ApiKeySignInController). An empty anonymous request is answered
    # 400, a wrong password 401 — the credentials are the payload.
    {:post, "/api/auth/api-keys"},
    # The web server's question before it issues a certificate for a name
    # during a handshake (OnDemandTlsController): no pipeline, no session.
    # 200 or 403 for the name in `domain`; with none, as here, 400.
    {:get, "/on-demand-tls"}
  ]

  @classified @sign_in_routes ++ @api_routes ++ @public_routes ++ @open_routes

  describe "route classification" do
    test "every route is classified" do
      router = MapSet.new(Phoenix.Router.routes(AlterneraWeb.Router), &{&1.verb, &1.path})
      classified = MapSet.new(@classified)

      unclassified = MapSet.difference(router, classified)
      stale = MapSet.difference(classified, router)

      # Both halves in one assertion: a renamed route violates both, and seeing
      # only the unclassified half sends you looking for a route that moved.
      problems =
        section("Routes the router defines that no table here classifies", unclassified) <>
          section("Routes classified here that the router no longer defines", stale)

      assert problems == "", """
      #{problems}
      Classify each new route in @sign_in_routes, @api_routes,
      @public_routes or @open_routes and let the matching test fire a
      real anonymous request at it — do not add it to a table without
      checking what it actually answers. Drop the ones that are gone.
      """
    end

    test "no route is classified twice" do
      duplicates =
        @classified
        |> Enum.frequencies()
        |> Enum.filter(fn {_route, count} -> count > 1 end)
        |> Enum.map(fn {route, _count} -> route end)

      assert duplicates == [], "Classified in more than one table: #{format_routes(duplicates)}"
    end
  end

  describe "unauthenticated access to protected routes" do
    test "browser routes redirect to sign-in", %{conn: conn} do
      for {verb, path} <- @sign_in_routes do
        resp = request(conn, verb, path)

        # Status first: `redirected_to/2` raises on anything else, and its
        # error does not say which route was being requested.
        assert resp.status == 302,
               "Expected #{label(verb, path)} to redirect to /sign-in, got: #{resp.status}"

        assert redirected_to(resp, 302) =~ "/sign-in",
               "Expected #{label(verb, path)} to redirect to /sign-in, got: " <>
                 redirected_to(resp, 302)
      end
    end

    test "JSON routes reject anonymous clients", %{conn: conn} do
      api_conn = put_req_header(conn, "accept", "application/json")

      for {verb, path} <- @api_routes do
        resp = request(api_conn, verb, path)

        assert resp.status in [401, 403],
               "Expected #{label(verb, path)} to return 401/403, got: #{resp.status}"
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
        original = Application.get_env(:alternera, flag)
        on_exit(fn -> Application.put_env(:alternera, flag, original) end)
        Application.put_env(:alternera, flag, false)

        resp = get(conn, path)

        assert resp.status == 404,
               "Expected GET #{path} with #{flag}=false to return 404, got: #{resp.status}"
      end
    end
  end

  describe "routes that serve anonymous clients" do
    test "public routes work without auth", %{conn: conn} do
      for {verb, path} <- @public_routes do
        resp = request(conn, verb, path)

        assert resp.status in [200, 302],
               "Expected public route #{label(verb, path)} to be served, got: #{resp.status}"

        if resp.status == 302 do
          refute redirected_to(resp, 302) =~ "/sign-in",
                 "Public route #{label(verb, path)} should not redirect to sign-in"
        end
      end
    end

    test "open routes are not gated on a session", %{conn: conn} do
      for {verb, path} <- @open_routes do
        resp = request(conn, verb, path)

        refute resp.status in [401, 403],
               "Expected #{label(verb, path)} to answer an anonymous client " <>
                 "rather than refuse it, got: #{resp.status}"
      end
    end
  end

  # A route pattern is not a request path: fill every :param and *glob with a
  # value the routers will accept. The value never reaches a controller — every
  # route here is answered by a pipeline plug or a LiveView mount first.
  defp request(conn, verb, path) do
    request_path =
      path
      |> String.replace(~r/\*[a-zA-Z_][a-zA-Z_0-9]*/, "probe")
      |> String.replace(~r/:[a-zA-Z_][a-zA-Z_0-9]*/, Ecto.UUID.generate())

    # `:*` is Phoenix's verb for a forward — any method reaches the plug.
    method = if verb == :*, do: :get, else: verb

    Phoenix.ConnTest.dispatch(conn, @endpoint, method, request_path, nil)
  end

  defp label(verb, path), do: "#{verb |> to_string() |> String.upcase()} #{path}"

  defp section(heading, routes) do
    if Enum.empty?(routes), do: "", else: "#{heading}:\n\n#{format_routes(routes)}\n"
  end

  defp format_routes(routes) do
    routes
    |> Enum.sort()
    |> Enum.map_join("", fn {verb, path} -> "  #{label(verb, path)}\n" end)
  end
end
