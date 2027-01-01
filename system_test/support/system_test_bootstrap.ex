defmodule Alternera.SystemTest.Bootstrap do
  @compile {:no_warn_undefined, Alternera.SystemTest.SystemTestHelper}
  @compile {:no_warn_undefined, Alternera.SystemTest.TestIdentity}
  @moduledoc """
  Bootstrap module for system tests.

  Starts only the necessary applications and services for system tests,
  without starting the proxy server (which should already be running).

  Usage at the top of each test file:

      Code.require_file("system_test/support/system_test_bootstrap.ex")
      Alternera.SystemTest.Bootstrap.start()
  """

  require Logger

  alias Alternera.SystemTest.TestIdentity
  alias AlterneraWeb.Plugs.DevServerChecks

  @recompile_timeout :timer.minutes(5)

  @system_test_tenant_id "b2512db0-3bef-42ec-a13f-02925c297063"
  @system_test_2_tenant_id "c3623ec1-4cf0-53fd-b24a-13a36d3a8174"

  def start do
    # Set log level to info to reduce noise during tests
    Logger.configure(level: :info)

    # Start necessary applications in dependency order
    start_applications([
      :crypto,
      :ssl,
      :inets,
      :logger,
      :telemetry,
      :telemetry_poller,
      :decimal,
      :jason,
      :mime,
      :nimble_options,
      :nimble_pool,
      :castore,
      :hpax,
      :mint,
      :finch,
      :req,
      :plug,
      :plug_crypto,
      :x509,
      :test_server,
      :ecto,
      :postgrex,
      :phoenix_pubsub
    ])

    # Start the Repo with minimal pool size for system tests
    # The dev server already has its own pool, we just need a small one for test queries
    repo_opts = [pool_size: 2]

    case Alternera.Repo.start_link(repo_opts) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> raise "Failed to start Repo: #{inspect(reason)}"
    end

    # Start PubSub (needed for pipeline cache clearing)
    case Phoenix.PubSub.Supervisor.start_link(name: Alternera.PubSub) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> Logger.warning("Could not start PubSub: #{inspect(reason)}")
    end

    # Load test support files (request_headers must be loaded first because
    # both system_test_helper and protocol_request_helper delegate to it;
    # test_identity must be loaded before the helpers that call it for
    # identity-aware defaults). These are require_file'd by name, not globbed
    # — a new support module is invisible until it is listed here.
    Code.require_file("system_test/support/test_request_headers.ex")
    Code.require_file("system_test/support/test_identity.ex")
    # traffic_bound before system_test_helper: the helper's traffic reads call
    # it, and so do ~20 test files directly.
    Code.require_file("system_test/support/traffic_bound.ex")
    Code.require_file("system_test/support/system_test_helper.ex")

    # Wire the runner's CLI tag filters (`mix run file.exs --exclude tag`)
    # into ExUnit. Only `mix test` parses --exclude/--include from argv;
    # `ExUnit.start/1` does NOT, so without this the tag gating in
    # run_system_test.sh (requires_ip_auth, requires_loopback_aliases, …)
    # would be silently inert.
    configure_exunit_tag_filters()

    skip_dev_server_checks()

    # Reset the system test tenant to known defaults before each test file.
    # This prevents state from a previous test file (rate limits, protocol settings,
    # passthrough mode, SSL skip hosts, etc.) from bleeding into the current file.
    reset_tenant_defaults()

    # The suites that drive tests through the ALTERNERA-TEST-* headers
    # need their clients opted in before the first request, whether or
    # not the file ever asks the helper for the user.
    opt_in_clients()

    # In basic-auth identity mode (TEST_AUTH_MODE=basic, feature 027) mint
    # per-tenant credentials via the target's test-mode API before any test
    # runs. No-op in ip mode. Runs after reset_tenant_defaults/0 so a
    # tenant reset can't invalidate the freshly minted identities.
    TestIdentity.provision!()

    Logger.info("[SystemTest] Bootstrap complete - connected to database")
    :ok
  end

  @doc """
  Start distributed mode for RPC calls to the running proxy.
  Call this before tests that need to use RPC.
  """
  def start_distributed do
    start_distributed_node()
  end

  defp start_applications(apps) do
    for app <- apps do
      case Application.ensure_all_started(app) do
        {:ok, _} -> :ok
        {:error, {:already_started, ^app}} -> :ok
        {:error, reason} -> Logger.warning("Could not start #{app}: #{inspect(reason)}")
      end
    end
  end

  # Parse --exclude/--include from System.argv() (forwarded by
  # `mix run file.exs <flags>`) and apply them to ExUnit's configuration.
  # Safe to call before ExUnit.start/1 in the test file: ensure_all_started
  # loads the app first, so the later start/configure calls keep these keys.
  defp configure_exunit_tag_filters do
    {opts, _args, _invalid} =
      OptionParser.parse(System.argv(), strict: [exclude: :keep, include: :keep])

    excludes = for {:exclude, tag} <- opts, do: String.to_atom(tag)
    includes = for {:include, tag} <- opts, do: String.to_atom(tag)

    if excludes != [] or includes != [] do
      {:ok, _} = Application.ensure_all_started(:ex_unit)
      ExUnit.configure(exclude: excludes, include: includes)
      Logger.info("[SystemTest] ExUnit tag filters: exclude=#{inspect(excludes)} include=#{inspect(includes)}")
    end
  end

  # A development server recompiles and checks migrations before every
  # request, about 200 ms each (`AlterneraWeb.Plugs.DevServerChecks`). One
  # plain call lets it do that for this file; every later `Req` call of this
  # VM carries the user-agent that skips it. That call is the only one to see
  # a compile error or a pending migration, so either of them stops the file,
  # and it waits for as long as a recompile may take.
  defp skip_dev_server_checks do
    base =
      System.get_env("API_BASE_URL") ||
        "http://127.0.0.1:#{System.get_env("PHOENIX_PORT", "4000")}"

    case Req.get("#{base}/api/test/exchanges",
           retry: false,
           redirect: false,
           receive_timeout: @recompile_timeout
         ) do
      {:ok, %{status: status, body: body}} when status >= 500 ->
        raise "#{base} answered #{status} before the first test, so its code or " <>
                "its database is not ready:\n\n#{error_text(body)}"

      {:ok, _response} ->
        :ok

      # Nothing listens there: no stale code to test, and some files need
      # only the proxy.
      {:error, %{reason: :econnrefused}} ->
        Logger.warning("[SystemTest] No server at #{base}")

      {:error, error} ->
        raise "no answer from #{base} before the first test: #{inspect(error)}"
    end

    Req.default_options(user_agent: DevServerChecks.system_test_agent())
  end

  # The code reloader answers with an HTML page; its text is the compiler's
  # output.
  defp error_text(body) when is_binary(body) do
    body
    |> String.replace(~r{<(style|script|head)\b.*?</\1>}s, "")
    |> String.replace(~r{<[^>]+>}, "")
    |> String.trim()
    |> String.slice(0, 4_000)
  end

  defp error_text(body), do: inspect(body)

  defp reset_tenant_defaults do
    alias Alternera.SystemTest.SystemTestHelper

    # Reset primary and secondary test tenants to clean baseline state.
    # This prevents rate limit counters, protocol settings, SSL skip hosts,
    # passthrough mode, etc. from a previous test file affecting the current one.
    for tenant_id <- [@system_test_tenant_id, @system_test_2_tenant_id] do
      SystemTestHelper.reset_tenant_to_defaults(tenant_id)
      SystemTestHelper.reset_rate_limit_counters(tenant_id)
    end
  end

  defp opt_in_clients do
    alias Alternera.SystemTest.SystemTestHelper

    SystemTestHelper.opt_in_system_test_clients()
  end

  defp start_distributed_node do
    case Node.alive?() do
      true ->
        Logger.info("[SystemTest] Node already running as #{Node.self()}")
        :ok

      false ->
        # Generate a unique node name for this test run
        node_name = :"system_test_#{:rand.uniform(100_000)}@127.0.0.1"
        cookie = String.to_atom(System.get_env("PROXY_COOKIE") || "alternera_secret")

        # A node started here takes no flag from a command line, and would
        # listen on every interface with a cookie this repository prints.
        Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})

        case Node.start(node_name, :longnames) do
          {:ok, _pid} ->
            Node.set_cookie(cookie)
            Logger.info("[SystemTest] Started distributed node as #{Node.self()}")

            # Connect to the proxy node — env-overridable so the
            # 024 worktree (rp024@127.0.0.1) is reachable.
            proxy_node =
              case System.get_env("PROXY_NODE") do
                nil -> :"alternera@127.0.0.1"
                val -> String.to_atom(val)
              end

            case Node.connect(proxy_node) do
              true ->
                Logger.info("[SystemTest] Connected to proxy node #{proxy_node}")
                :ok

              false ->
                Logger.warning(
                  "[SystemTest] Could not connect to proxy node #{proxy_node} - RPC calls may fail"
                )

                :ok
            end

          {:error, reason} ->
            Logger.warning(
              "[SystemTest] Could not start distributed node: #{inspect(reason)} - RPC calls may fail"
            )

            :ok
        end
    end
  end
end
