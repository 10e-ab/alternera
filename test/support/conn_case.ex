defmodule ReactiveProxyWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use ReactiveProxyWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias ReactiveProxy.Proxy.Authenticator

  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.RateLimiting.RateLimitManager
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.StreamBuffer

  using do
    quote do
      # The default endpoint for testing
      @endpoint ReactiveProxyWeb.Endpoint

      use ReactiveProxyWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import ReactiveProxyWeb.ConnCase
      import ReactiveProxy.Factory
    end
  end

  setup tags do
    ReactiveProxy.DataCase.setup_sandbox(tags)

    # For async tests, start isolated instances of singletons
    if tags[:async] do
      # `:settings_cache_db` (module tag) lets the isolated cache reach the DB
      # for reads it performs itself — e.g. the tenant's active certificate id.
      # Off by default: see SettingsCache.start_test_instance/2.
      {:ok, cache_pid} =
        SettingsCache.start_test_instance(self(), db_access: tags[:settings_cache_db] == true)

      Authenticator.start_test_instance(self())

      {:ok, rate_limit_pid} =
        RateLimitManager.start_test_instance(self())

      {:ok, stream_buffer_pid} = StreamBuffer.start_test_instance(self())

      {:ok, routing_engine_pid} =
        Pipelines.Engine.start_test_instance(self())

      on_exit(fn ->
        # Use try/catch to handle race conditions where processes may have
        # already terminated between the alive? check and the stop call
        try do
          if Process.alive?(cache_pid), do: GenServer.stop(cache_pid, :normal, 100)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(rate_limit_pid), do: GenServer.stop(rate_limit_pid, :normal, 100)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(stream_buffer_pid),
            do: GenServer.stop(stream_buffer_pid, :normal, 100)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(routing_engine_pid),
            do: GenServer.stop(routing_engine_pid, :normal, 100)
        catch
          :exit, _ -> :ok
        end
      end)
    end

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
