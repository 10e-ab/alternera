defmodule AlterneraProxy.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use AlterneraProxy.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `AlterneraProxy.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  use ExUnit.CaseTemplate

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.RateLimiting.RateLimitManager
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.StreamBuffer
  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      alias AlterneraProxy.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import AlterneraProxy.DataCase
      import AlterneraProxy.Factory
    end
  end

  setup tags do
    AlterneraProxy.DataCase.setup_sandbox(tags)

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

    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  # Each `start_owner!` below holds one real Postgres backend for the whole
  # test, so an unconditional checkout costs `max_cases` connections whether or
  # not the test uses that repo. Only `Repo` earns that: everything else is
  # opt-in, which is why `config/test.exs` sizes their pools far below
  # `schedulers_online() * 2`. Tag a test to get one.
  #
  #   :use_traffic_repo — writes that go through `TrafficRepo` from a process
  #     the test does not own (e.g. ConnectionRecorder's `Task.start`).
  #   :use_oban_repo    — reads or writes against `oban_jobs`, including
  #     `use Oban.Testing, repo: AlterneraProxy.ObanRepo`. Oban itself needs
  #     nothing here: test env runs `testing: :inline`, whose engine executes
  #     jobs in-process and never touches the database.
  #   :use_search_repo  — code that reaches `SearchRepo` directly. Application
  #     code should not: `:search_repo` and `:traffic_repo` point at the
  #     sandboxed `Repo` in this env, and both `SearchLive.search_repo/0` and
  #     `Timeline.repo/0` read them from application env, which every process
  #     sees.
  def setup_sandbox(tags) do
    pid = Sandbox.start_owner!(AlterneraProxy.Repo, shared: not tags[:async])

    optional =
      for {tag, repo} <- [
            use_traffic_repo: AlterneraProxy.TrafficRepo,
            use_oban_repo: AlterneraProxy.ObanRepo,
            use_search_repo: AlterneraProxy.SearchRepo
          ],
          tags[tag],
          do: Sandbox.start_owner!(repo, shared: not tags[:async])

    on_exit(fn ->
      Enum.each(optional, &Sandbox.stop_owner/1)
      Sandbox.stop_owner(pid)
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
