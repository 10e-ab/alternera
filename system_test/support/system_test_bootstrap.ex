defmodule ReactiveProxy.SystemTest.Bootstrap do
  @compile {:no_warn_undefined, ReactiveProxy.SystemTest.SystemTestHelper}
  @moduledoc """
  Bootstrap module for system tests.

  Starts only the necessary applications and services for system tests,
  without starting the proxy server (which should already be running).

  Usage at the top of each test file:

      Code.require_file("system_test/support/system_test_bootstrap.ex")
      ReactiveProxy.SystemTest.Bootstrap.start()
  """

  require Logger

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

    case ReactiveProxy.Repo.start_link(repo_opts) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> raise "Failed to start Repo: #{inspect(reason)}"
    end

    # Start PubSub (needed for routing rule cache clearing)
    case Phoenix.PubSub.Supervisor.start_link(name: ReactiveProxy.PubSub) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> Logger.warning("Could not start PubSub: #{inspect(reason)}")
    end

    # Load test support files (request_headers must be loaded first because
    # both system_test_helper and protocol_request_helper delegate to it).
    Code.require_file("system_test/support/test_request_headers.ex")
    Code.require_file("system_test/support/system_test_helper.ex")

    # Reset the system test tenant to known defaults before each test file.
    # This prevents state from a previous test file (rate limits, protocol settings,
    # passthrough mode, SSL skip hosts, etc.) from bleeding into the current file.
    reset_tenant_defaults()

    # Spec 021-implement-a-byte (T037): when the system test tenants run on the
    # byte-faithful forwarding path, the tests in the categories listed in
    # `specs/021-implement-a-byte/T037-triage-notes.md` rely on parse-reserialize
    # semantics (decompression for storage, header injection, rule transformations,
    # protocol bridging, …) and are intentionally not exercised on this path.
    # Mark them with `@moduletag :byte_faithful_incompatible` and exclude them at
    # the ExUnit configuration level when force_parse_reserialize is false for
    # the primary system test tenant.
    configure_byte_faithful_excludes()

    Logger.info("[SystemTest] Bootstrap complete - connected to database")
    :ok
  end

  defp configure_byte_faithful_excludes do
    if byte_faithful_active?() do
      Logger.info(
        "[SystemTest] Byte-faithful path active for system test tenant — " <>
          "excluding tests tagged :byte_faithful_incompatible"
      )

      ExUnit.configure(exclude: [:byte_faithful_incompatible])
    else
      :ok
    end
  end

  defp byte_faithful_active? do
    alias ReactiveProxy.Accounts.Tenant

    case Tenant.get_by_id(%{id: @system_test_tenant_id}, authorize?: false) do
      {:ok, %{force_parse_reserialize: false}} -> true
      _ -> false
    end
  rescue
    _ -> false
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

  defp reset_tenant_defaults do
    alias ReactiveProxy.SystemTest.SystemTestHelper

    # Reset primary and secondary test tenants to clean baseline state.
    # This prevents rate limit counters, protocol settings, SSL skip hosts,
    # passthrough mode, etc. from a previous test file affecting the current one.
    for tenant_id <- [@system_test_tenant_id, @system_test_2_tenant_id] do
      SystemTestHelper.reset_tenant_to_defaults(tenant_id)
      SystemTestHelper.reset_rate_limit_counters(tenant_id)
    end
  end

  defp start_distributed_node do
    case Node.alive?() do
      true ->
        Logger.info("[SystemTest] Node already running as #{Node.self()}")
        :ok

      false ->
        # Generate a unique node name for this test run
        node_name = :"system_test_#{:rand.uniform(100_000)}@127.0.0.1"
        cookie = :reactive_proxy_secret

        case Node.start(node_name, :longnames) do
          {:ok, _pid} ->
            Node.set_cookie(cookie)
            Logger.info("[SystemTest] Started distributed node as #{Node.self()}")

            # Connect to the proxy node — env-overridable so the
            # 024 worktree (rp024@127.0.0.1) is reachable.
            proxy_node =
              case System.get_env("PROXY_NODE") do
                nil -> :"reactive_proxy@127.0.0.1"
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
