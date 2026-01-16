defmodule ReactiveProxy.SystemTest.Bootstrap do
  @moduledoc """
  Bootstrap module for system tests.

  Starts only the necessary applications and services for system tests,
  without starting the proxy server (which should already be running).

  Usage at the top of each test file:

      Code.require_file("system_tests/support/system_test_bootstrap.ex")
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
      :ranch,
      :cowlib,
      :cowboy,
      :plug_cowboy,
      :x509,
      :test_server,
      :ecto,
      :postgrex,
      :phoenix_pubsub
    ])

    # Start the Repo
    case ReactiveProxy.Repo.start_link([]) do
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
    Code.require_file("system_tests/support/integration_test_helper.ex")

    Logger.info("[SystemTest] Bootstrap complete - connected to database")
    :ok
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
end
