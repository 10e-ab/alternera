defmodule ReactiveProxy.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use ReactiveProxy.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias ReactiveProxy.Proxy.{Authenticator, RoutingRuleEngine}
  alias ReactiveProxy.RateLimiting.RateLimitManager
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.StreamBuffer

  using do
    quote do
      alias ReactiveProxy.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import ReactiveProxy.DataCase
      import ReactiveProxy.Factory
    end
  end

  setup tags do
    ReactiveProxy.DataCase.setup_sandbox(tags)

    # In tests, route timeline queries through the sandboxed Repo so they can
    # see data inserted via Ash (which uses Repo). In prod/dev, SearchRepo is used.
    Process.put(:timeline_repo, ReactiveProxy.Repo)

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
        RoutingRuleEngine.start_test_instance(self())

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

    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    pid = Sandbox.start_owner!(ReactiveProxy.Repo, shared: not tags[:async])
    oban_pid = Sandbox.start_owner!(ReactiveProxy.ObanRepo, shared: not tags[:async])
    search_pid = Sandbox.start_owner!(ReactiveProxy.SearchRepo, shared: not tags[:async])

    # Opt-in: checkout TrafficRepo sandbox for tests tagged with :use_traffic_repo.
    # Required by ConnectionRecorder tests where Task.start processes write via TrafficRepo.
    if tags[:use_traffic_repo] do
      traffic_pid = Sandbox.start_owner!(ReactiveProxy.TrafficRepo, shared: not tags[:async])
      on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)
    end

    on_exit(fn ->
      Sandbox.stop_owner(pid)
      Sandbox.stop_owner(oban_pid)
      Sandbox.stop_owner(search_pid)
    end)
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
