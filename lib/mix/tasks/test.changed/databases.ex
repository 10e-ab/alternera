defmodule Mix.Tasks.Test.Changed.Databases do
  @moduledoc """
  Gives a partitioned `mix test.changed` run a set of test databases that no
  other run is using.

  The databases are named `alternera_test<base><i>`, and the base is
  `MIX_TEST_PARTITION`, usually unset, so every checkout of the project names
  the same ones. Two runs on one set blocked each other: one run's
  `CREATE TABLE … PARTITION OF` and the other's inserts waited for each
  other's locks, which failed tests that had nothing wrong with them.

  A run claims its base before its partitions start and holds it until they
  have finished. When the base is taken it tries `<base>_run2_`, then
  `<base>_run3_`, up to `@max_sets`. Sets are reused, so there are only ever
  as many as there were runs at the same time; a set's first run creates
  and migrates it.

  The claim is a session-level advisory lock in the server's `postgres`
  database, so it also covers separate clones, and Postgres drops it when the
  run's connection closes, however the run ended. A base is also taken while
  one of its databases has a client connected: a checkout from before this
  module takes no lock, a killed run can leave its partitions running, and a
  plain `mix test` may be on one of them.
  """

  use Boundary, classify_to: AlterneraWeb

  @max_sets 5
  @connection_keys [:username, :password, :hostname, :port, :ssl, :socket_options]

  @doc """
  Calls `fun` with a free base for `n` partitions, `base` itself when it is
  free, and holds the claim until `fun` returns.
  The application's configuration must be loaded (`mix app.config`).

  `name` gives the database of a base and partition number (a test passes
  its own).
  """
  @spec with_free_base(
          String.t(),
          pos_integer(),
          (String.t() -> result),
          (String.t(), pos_integer() -> String.t())
        ) :: result
        when result: term()
  def with_free_base(base, n, fun, name \\ &name/2) do
    conn = connect!()

    try do
      free = claim!(conn, base, n, name)

      if free != base do
        Mix.shell().info(
          "#{range(base, n)} are in use by another run; this one uses #{range(free, n)}"
        )
      end

      fun.(free)
    after
      release(conn)
    end
  end

  # Unlocked before closing: Postgres ends a session a moment after its
  # connection closes, and a run started in between would find the base taken.
  defp release(conn) do
    case Postgrex.query(conn, "SELECT pg_advisory_unlock_all()", []) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Mix.shell().error("could not release the test databases: #{Exception.message(error)}")
    end

    GenServer.stop(conn)
  end

  defp claim!(conn, base, n, name) do
    candidates = [base | Enum.map(2..@max_sets, &"#{base}_run#{&1}_")]

    Enum.find(candidates, &claim?(conn, &1, n, name)) ||
      Mix.raise(
        "all #{@max_sets} sets of test databases from #{range(base, n)} on are in use. " <>
          "Wait for a run to finish, or set MIX_TEST_PARTITION to a name of your own."
      )
  end

  # The lock first: between two runs that both take it, the second cannot
  # look for connections before the first has made its own.
  defp claim?(conn, base, n, name) do
    key = "alternera test databases #{base}"

    cond do
      not one!(conn, "SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [key]) ->
        false

      connected?(conn, Enum.map(1..n, &name.(base, &1))) ->
        one!(conn, "SELECT pg_advisory_unlock(hashtextextended($1, 0))", [key])
        false

      true ->
        true
    end
  end

  defp connected?(conn, databases) do
    one!(
      conn,
      "SELECT EXISTS (SELECT FROM pg_stat_activity " <>
        "WHERE backend_type = 'client backend' AND datname = ANY($1))",
      [databases]
    )
  end

  defp one!(conn, sql, params) do
    %{rows: [[value]]} = Postgrex.query!(conn, sql, params)
    value
  end

  defp connect! do
    {:ok, _} = Application.ensure_all_started(:postgrex)

    {:ok, conn} =
      :alternera
      |> Application.fetch_env!(Alternera.Repo)
      |> Keyword.take(@connection_keys)
      # One connection: the lock belongs to the session that took it.
      |> Keyword.merge(database: "postgres", pool_size: 1)
      |> Postgrex.start_link()

    conn
  end

  defp range(base, n), do: "#{name(base, 1)} to #{name(base, n)}"

  # As config/runtime.exs names them.
  defp name(base, i), do: "alternera_test#{base}#{i}"
end
