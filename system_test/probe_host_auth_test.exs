# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/db_verifier.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ProbeHostAuthTest do
  @moduledoc """
  End-to-end system tests for host-bound authorization on probes (025 T010).

  Probes are triggered ON THE LIVE PROXY NODE via `:rpc.call` (the token cache,
  host matcher, and proxy egress under test all live there), with TestServer in
  this BEAM standing in for the IdP (`/token`) and the target API. TestServer
  routes are single-use FIFO and unexpected requests raise, so "exactly one
  /token call" is enforced by the harness itself.

  Scenario numbers refer to `specs/025-host-bound-authorization/spec.md`.

  Run with: ./system_test/run_system_test.sh system_test/probe_host_auth_test.exs
  Requires: proxy running on 8888 as a named node (alternera_proxy@127.0.0.1 or
  $PROXY_NODE) — probes egress through it and it must see this run's code.
  """

  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test

  alias AlterneraProxy.SystemTest.Bootstrap
  alias AlterneraProxy.SystemTest.DbVerifier
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache
  alias AlterneraProxy.Testing.Environment
  alias AlterneraProxy.Testing.ProbeExecutor
  alias AlterneraProxy.Testing.Test, as: ProbeTest
  alias AlterneraProxy.Testing.Variable

  @pass_assertions %{
    "combinator" => "and",
    "assertions" => [
      %{"type" => "status_code", "operator" => "equals", "value" => 200, "enabled" => true}
    ]
  }

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"alternera_proxy@127.0.0.1"
      val -> String.to_atom(val)
    end
  end

  defp rpc!(module, fun, args) do
    case :rpc.call(proxy_node(), module, fun, args) do
      {:badrpc, reason} -> raise "RPC #{inspect(module)}.#{fun} failed: #{inspect(reason)}"
      result -> result
    end
  end

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    # Probes run on the live node via RPC — distribution must be up.
    Bootstrap.start_distributed()

    unless Node.ping(proxy_node()) == :pong do
      raise """
      Cannot reach proxy node #{inspect(proxy_node())}. Start the proxy with:

          iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server
      """
    end

    # AuthProfile write hooks encrypt via the local Vault and invalidate the
    # local AuthTokenCache; this BEAM doesn't run the app supervision tree, so
    # start both here for the hooks' sake. The cache under test is the LIVE
    # node's (invalidated via RPC per test); both nodes share the same fixed
    # dev CLOAK_KEY, so live-node decryption of script-encrypted secrets works.
    for start <- [&AlterneraProxy.Vault.start_link/1, &AuthTokenCache.start_link/1] do
      case start.([]) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    host = URI.parse(TestServer.url("/")).host

    on_exit(fn ->
      # Best effort: drop this test's profiles and clear the LIVE node's
      # matcher/token caches so state can't leak into the next test/file.
      for profile <- list_profiles(tenant.id) do
        Ash.destroy!(profile, tenant: tenant.id, authorize?: false)
        rpc_invalidate(tenant.id, profile.id)
      end

      # The probes too. They cannot intercept traffic (`TestMatcher` rejects
      # `:probe` before matching), so leaving them behind breaks nothing — but
      # a run killed mid-file leaves rows named "Host Auth Probe N" with empty
      # conditions sitting in the shared tenant, which is exactly what a
      # catch-all mock looks like to anyone triaging a later suite.
      for probe <- list_probes(tenant.id) do
        Ash.destroy!(probe, tenant: tenant.id, authorize?: false)
      end

      rpc_invalidate(tenant.id, nil)
    end)

    %{tenant: tenant, host: host}
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp list_profiles(tenant_id) do
    AuthProfile
    |> Ash.Query.for_read(:read)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
  end

  defp list_probes(tenant_id) do
    ProbeTest
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(type == :probe)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
  end

  defp rpc_invalidate(tenant_id, profile_id) do
    rpc!(AuthHostMatcher, :invalidate, [tenant_id])
    if profile_id, do: rpc!(AuthTokenCache, :invalidate_profile, [profile_id])
    :ok
  end

  defp create_profile(tenant, attrs) do
    defaults = %{
      name: "Probe Auth #{System.unique_integer([:positive])}",
      grant_type: :oauth2_client_credentials,
      token_url: "http://idp.invalid/token",
      client_id: "demo",
      client_secret: "s3cret",
      # TestServer is plain http on a random port; a profile's token otherwise
      # goes only to https on the default port.
      allow_http: true,
      port: URI.parse(TestServer.url("/")).port
    }

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    rpc_invalidate(tenant.id, profile.id)
    profile
  end

  defp create_probe(tenant, attrs) do
    defaults = %{
      name: "Host Auth Probe #{System.unique_integer([:positive])}",
      type: :probe,
      tenant_id: tenant.id,
      # Required by Test.create (mock-oriented attribute); unused by probes.
      status_code: 200,
      target_method: "GET",
      assertions: @pass_assertions
    }

    ProbeTest
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Executes the probe ON THE LIVE NODE, where the real token cache/matcher and
  # proxy egress live.
  defp run_probe(test, tenant_id, opts \\ []) do
    opts = Keyword.put_new(opts, :actor, AlterneraProxy.SystemActor.new())

    case rpc!(ProbeExecutor, :execute, [test, tenant_id, opts]) do
      {:ok, execution} -> execution
      other -> raise "probe execution failed: #{inspect(other)}"
    end
  end

  # One single-use IdP stub; an unexpected extra /token request fails the test
  # (TestServer raises on unmatched requests).
  defp add_token_route(path, token, opts \\ []) do
    expires_in = Keyword.get(opts, :expires_in, 3600)

    TestServer.add(path,
      via: :post,
      to: fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{access_token: token, token_type: "Bearer", expires_in: expires_in})
        )
      end
    )
  end

  defp add_orders_route(path) do
    TestServer.add(path,
      via: :get,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"orders":[]}))
      end
    )
  end

  # Matches on the exact URL path — a substring match would let "/orders_s1"
  # also match "/orders_s12" exchanges from a sibling test.
  defp recorded_request_header(tenant_id, path, header_name) do
    exchange =
      DbVerifier.wait_for_exchange(tenant_id, fn ex ->
        URI.parse(ex.url || "").path == path
      end)

    value =
      Enum.find_value(exchange.request_headers || %{}, fn {k, v} ->
        if String.downcase(to_string(k)) == String.downcase(header_name), do: v
      end)

    {exchange, value}
  end

  # ── scenarios ─────────────────────────────────────────────────────────────

  test "s1+s2: fresh token injected, probe passes; second run reuses the cache", %{
    tenant: tenant,
    host: host
  } do
    add_token_route("/token_s1", "tok-1")
    add_orders_route("/orders_s1")
    add_orders_route("/orders_s1")

    create_profile(tenant, %{
      host_pattern: host,
      token_url: TestServer.url("/token_s1")
    })

    probe = create_probe(tenant, %{target_url: TestServer.url("/orders_s1")})

    execution1 = run_probe(probe, tenant.id)
    assert execution1.execution_result == :success

    # Scenario 2: cache hit — the single /token route above is already
    # consumed, so a second token fetch would raise in TestServer.
    execution2 = run_probe(probe, tenant.id)
    assert execution2.execution_result == :success

    # The injected header reached the upstream (recorded original-case).
    {_exchange, auth_value} = recorded_request_header(tenant.id, "/orders_s1", "authorization")
    assert auth_value == "Bearer tok-1"

    # FR-012: the token POST itself rode the proxy and was recorded.
    {token_exchange, _} = recorded_request_header(tenant.id, "/token_s1", "content-type")
    assert token_exchange.method == "POST"
  end

  test "s3: short expires_in forces a refresh on the next run", %{tenant: tenant, host: host} do
    # 1s lifetime is already inside the 30s refresh skew → every run refetches.
    add_token_route("/token_s3", "tok-1", expires_in: 1)
    add_token_route("/token_s3", "tok-2", expires_in: 1)
    add_orders_route("/orders_s3")
    add_orders_route("/orders_s3")

    create_profile(tenant, %{
      host_pattern: host,
      token_url: TestServer.url("/token_s3")
    })

    probe = create_probe(tenant, %{target_url: TestServer.url("/orders_s3")})

    assert run_probe(probe, tenant.id).execution_result == :success
    assert run_probe(probe, tenant.id).execution_result == :success

    # The second run carried the refreshed token.
    {_exchange, auth_value} = recorded_request_header(tenant.id, "/orders_s3", "authorization")
    assert auth_value in ["Bearer tok-1", "Bearer tok-2"]

    # Exchange recording is async, so run 2's /orders_s3 exchange (the one
    # carrying the refreshed tok-2) may not be persisted the instant
    # run_probe/2 returns. Wait for the exchange that carries tok-2 rather than
    # reading whichever exchange is "latest" right now — that races the async
    # write and can still surface run 1's tok-1 (the ~35% flake this fixes). If
    # the refresh were genuinely broken, no tok-2 exchange is ever written and
    # this times out, correctly failing the test.
    latest =
      DbVerifier.wait_for_exchange(
        tenant.id,
        fn ex ->
          URI.parse(ex.url || "").path == "/orders_s3" and
            request_auth_header(ex) == "Bearer tok-2"
        end,
        timeout: 5000
      )

    assert request_auth_header(latest) == "Bearer tok-2"
  end

  # Extracts the Authorization header value from a recorded exchange
  # (case-insensitive header key), or nil if absent.
  defp request_auth_header(exchange) do
    Enum.find_value(exchange.request_headers || %{}, fn {k, v} ->
      if String.downcase(to_string(k)) == "authorization", do: v
    end)
  end

  test "s4: pre-set Authorization header value is replaced", %{tenant: tenant, host: host} do
    add_token_route("/token_s4", "tok-1")
    add_orders_route("/orders_s4")

    create_profile(tenant, %{
      host_pattern: host,
      token_url: TestServer.url("/token_s4")
    })

    probe =
      create_probe(tenant, %{
        target_url: TestServer.url("/orders_s4"),
        request_headers: %{"aUtHoRiZaTiOn" => "Bearer stale"}
      })

    assert run_probe(probe, tenant.id).execution_result == :success

    {_exchange, auth_value} = recorded_request_header(tenant.id, "/orders_s4", "authorization")
    assert auth_value == "Bearer tok-1"
    refute auth_value =~ "stale"
  end

  test "s5: use_host_auth false sends the recorded header, no token call", %{
    tenant: tenant,
    host: host
  } do
    # NO /token route: a token fetch would raise in TestServer.
    add_orders_route("/orders_s5")

    create_profile(tenant, %{
      host_pattern: host,
      token_url: TestServer.url("/token_s5")
    })

    probe =
      create_probe(tenant, %{
        target_url: TestServer.url("/orders_s5"),
        use_host_auth: false,
        request_headers: %{"Authorization" => "Bearer stale"}
      })

    assert run_probe(probe, tenant.id).execution_result == :success

    {_exchange, auth_value} = recorded_request_header(tenant.id, "/orders_s5", "authorization")
    assert auth_value == "Bearer stale"
  end

  test "s10: wrong secret fails the execution loudly; target never hit", %{
    tenant: tenant,
    host: host
  } do
    # NO /orders route: reaching the target would raise in TestServer.
    TestServer.add("/token_s10",
      via: :post,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          401,
          Jason.encode!(%{error: "unauthorized_client", error_description: "bad credentials"})
        )
      end
    )

    create_profile(tenant, %{
      host_pattern: host,
      token_url: TestServer.url("/token_s10"),
      client_secret: "wrong"
    })

    probe = create_probe(tenant, %{target_url: TestServer.url("/orders_s10")})
    execution = run_probe(probe, tenant.id)

    assert execution.execution_result == :error
    assert execution.failure_reason =~ "auth_token_fetch_failed"
    assert execution.failure_reason =~ "401"
  end

  test "s12: {{VAR}} token_url resolves per environment with independent caches", %{
    tenant: tenant,
    host: host
  } do
    add_token_route("/token_env_a", "tok-a")
    add_token_route("/token_env_b", "tok-b")

    for _ <- 1..3, do: add_orders_route("/orders_s12")

    {env_a, env_b} = create_environments(tenant)

    create_variable(tenant, env_a.id, "TOKEN_URL", TestServer.url("/token_env_a"))
    create_variable(tenant, env_b.id, "TOKEN_URL", TestServer.url("/token_env_b"))

    create_profile(tenant, %{host_pattern: host, token_url: "{{TOKEN_URL}}"})

    probe = create_probe(tenant, %{target_url: TestServer.url("/orders_s12")})

    assert run_probe(probe, tenant.id, environment_id: env_a.id).execution_result == :success
    assert run_probe(probe, tenant.id, environment_id: env_b.id).execution_result == :success

    # Per-environment cache: re-running under env A must NOT refetch (its
    # single /token_env_a route is consumed).
    assert run_probe(probe, tenant.id, environment_id: env_a.id).execution_result == :success

    cleanup_environments(tenant, [env_a, env_b])
  end

  test "s13: static token passes, then fails once expired", %{tenant: tenant, host: host} do
    add_orders_route("/orders_s13")

    profile =
      create_profile(tenant, %{
        host_pattern: host,
        grant_type: :static_token,
        client_id: nil,
        client_secret: nil,
        static_token: "stok-1",
        # UTC-only DB: this minimal BEAM doesn't run tzdata.
        static_token_expires_at:
          DateTime.add(DateTime.utc_now(), 2, :second, Calendar.UTCOnlyTimeZoneDatabase)
      })

    probe = create_probe(tenant, %{target_url: TestServer.url("/orders_s13")})

    assert run_probe(probe, tenant.id).execution_result == :success

    {_exchange, auth_value} = recorded_request_header(tenant.id, "/orders_s13", "authorization")
    assert auth_value == "Bearer stok-1"

    Process.sleep(2500)
    rpc_invalidate(tenant.id, profile.id)

    execution = run_probe(probe, tenant.id)
    assert execution.execution_result == :error
    assert execution.failure_reason =~ "auth_token_fetch_failed"
    assert execution.failure_reason =~ "expired"
  end

  test "s14: exact pattern beats wildcard on the live node's matcher", %{tenant: tenant} do
    port = URI.parse(TestServer.url("/")).port
    exact = create_profile(tenant, %{host_pattern: "api.demo.test"})
    wildcard = create_profile(tenant, %{host_pattern: "*.demo.test"})

    assert {:ok, matched_exact} = rpc!(AuthHostMatcher, :match_url, [tenant.id, "http://api.demo.test:#{port}/"])
    assert matched_exact.id == exact.id

    assert {:ok, matched_wild} = rpc!(AuthHostMatcher, :match_url, [tenant.id, "http://other.demo.test:#{port}/"])
    assert matched_wild.id == wildcard.id

    assert :nomatch = rpc!(AuthHostMatcher, :match_url, [tenant.id, "http://unrelated.example:#{port}/"])
  end

  # ── environment helpers (scenario 12) ─────────────────────────────────────

  defp create_environments(tenant) do
    env_a = create_environment(tenant, "HostAuth Env A #{System.unique_integer([:positive])}")
    env_b = create_environment(tenant, "HostAuth Env B #{System.unique_integer([:positive])}")
    {env_a, env_b}
  end

  defp create_environment(tenant, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id)
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp create_variable(tenant, environment_id, key, value) do
    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: key, value: value, environment_id: environment_id},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp cleanup_environments(tenant, environments) do
    for env <- environments do
      Ash.destroy!(env, tenant: tenant.id, authorize?: false)
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
