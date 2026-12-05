defmodule Alternera.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Alternera.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  use ExUnit.CaseTemplate

  alias Alternera.Pipelines
  alias Alternera.Proxy.Authenticator
  alias Alternera.RateLimiting.RateLimitManager
  alias Alternera.SettingsCache
  alias Alternera.StreamBuffer
  alias Ecto.Adapters.SQL.Sandbox

  require Logger

  using do
    quote do
      alias Alternera.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Alternera.DataCase
      import Alternera.Factory
    end
  end

  setup tags do
    Alternera.DataCase.setup_sandbox(tags)

    # For async tests, start isolated instances of singletons
    if tags[:async], do: Alternera.DataCase.start_test_instances(tags)

    :ok
  end

  @doc """
  Starts the isolated instances of the singletons an async test uses
  (settings cache, authenticator, rate limits, stream buffer, pipeline
  engine), pointed at by the calling process, and stops them on exit.
  `start_shared_sandbox/0` calls it from a `setup_all`.
  """
  def start_test_instances(tags) do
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
  #     `use Oban.Testing, repo: Alternera.ObanRepo`. Oban itself needs
  #     nothing here: test env runs `testing: :inline`, whose engine executes
  #     jobs in-process and never touches the database.
  #   :use_search_repo  — code that reaches `SearchRepo` directly. Application
  #     code should not: `:search_repo` and `:traffic_repo` point at the
  #     sandboxed `Repo` in this env, and both `SearchLive.search_repo/0` and
  #     `Timeline.repo/0` read them from application env, which every process
  #     sees.
  def setup_sandbox(tags) do
    pid =
      case tags[:shared_sandbox] do
        owner when is_pid(owner) -> join_shared_sandbox(owner)
        nil -> Sandbox.start_owner!(Alternera.Repo, shared: not tags[:async])
      end

    optional =
      for {tag, repo} <- [
            use_traffic_repo: Alternera.TrafficRepo,
            use_oban_repo: Alternera.ObanRepo,
            use_search_repo: Alternera.SearchRepo
          ],
          tags[tag],
          do: Sandbox.start_owner!(repo, shared: not tags[:async])

    on_exit(fn ->
      Enum.each(optional, &Sandbox.stop_owner/1)
      if pid, do: Sandbox.stop_owner(pid)
    end)

    # Registered after the owner's stop, so it runs before it (`on_exit`
    # callbacks run last registered, first).
    test_pid = self()
    on_exit(fn -> stop_editing_sessions_of(test_pid) end)
  end

  # Stops the editing sessions this test's processes opened (a session takes
  # its opener's `$callers`), while the test's connection is still there. A
  # page opens sessions on keys a test cannot name (a new draft's random
  # `new:` key); left running, one fails its next write once the owner is
  # gone and, being `:transient`, is restarted into the same failure until
  # `Editing.SessionSupervisor` reaches its restart intensity and shuts
  # down every other test's sessions with it.
  defp stop_editing_sessions_of(test_pid) do
    supervisor = Alternera.Editing.SessionSupervisor

    if Process.whereis(supervisor) do
      for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(supervisor),
          is_pid(pid),
          test_pid in Alternera.ScopedEnv.callers_of(pid),
          do: DynamicSupervisor.terminate_child(supervisor, pid)
    end

    :ok
  end

  @shared_savepoint "data_case_shared_sandbox"

  @doc """
  For a module's `setup_all`: one sandbox connection for the whole module,
  so that a large fixture is built once rather than before every test.
  Returns `%{shared_sandbox: owner}`, which `setup_sandbox/1` finds in each
  test's context: the test joins that connection, behind a savepoint it
  rolls back to on exit, so each test starts from what `setup_all` built
  and never sees another test's writes. The module's tests run one after
  another (ExUnit runs an async module's tests serially), so they never
  share the connection at the same time; other modules keep their own.

  The calling process gets the isolated singletons a test gets
  (`start_test_instances/1`), so the build runs as a test would. Caches
  outside the database that a test fills (the pipelines ETS cache keyed by
  tenant, say) are not rolled back: a module that writes clears them for
  its tenant on exit.
  """
  def start_shared_sandbox(tags \\ %{}) do
    owner = Sandbox.start_owner!(Alternera.Repo, shared: false)
    start_test_instances(tags)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    %{shared_sandbox: owner}
  end

  defp join_shared_sandbox(owner) do
    allow_shared!(owner)
    # Outside the savepoint the sandbox wraps each statement in (which a
    # savepoint made inside it would not outlive).
    Alternera.Repo.query!("SAVEPOINT #{@shared_savepoint}", [], sandbox_subtransaction: false)

    on_exit(fn ->
      # on_exit runs in a process of its own, which needs the connection too.
      allow_shared!(owner)

      Alternera.Repo.query!("ROLLBACK TO SAVEPOINT #{@shared_savepoint}", [],
        sandbox_subtransaction: false
      )
    end)

    # The owner outlives the test: setup_sandbox/1 has nothing to stop.
    nil
  end

  defp allow_shared!(owner) do
    case Sandbox.allow(Alternera.Repo, owner, self()) do
      :ok ->
        :ok

      {:already, _} ->
        :ok

      other ->
        Logger.error("Could not join the shared test sandbox: #{inspect(other)}")
        raise "could not join the shared test sandbox: #{inspect(other)}"
    end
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
