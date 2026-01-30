defmodule ReactiveProxy.SystemTest.Bootstrap do
  @moduledoc """
  Bootstrap module for system tests.

  Starts only the necessary applications and services for system tests,
  without starting the proxy server (which should already be running).

  Usage at the top of each test file:

      Code.require_file("system_test/support/system_test_bootstrap.ex")
      ReactiveProxy.SystemTest.Bootstrap.start()
  """

  require Logger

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

    # Load test support files
    Code.require_file("system_test/support/system_test_helper.ex")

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

            # Connect to the proxy node
            proxy_node = :"reactive_proxy@127.0.0.1"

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
