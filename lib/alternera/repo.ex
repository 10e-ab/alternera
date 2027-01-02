defmodule Alternera.Repo do
  use AshPostgres.Repo,
    otp_app: :alternera

  alias Alternera.KeptReads
  alias Ecto.Adapters.SQL

  @impl true
  def installed_extensions do
    # Add extensions here, and the migration generator will install them.
    ["ash-functions", "citext"]
  end

  # Don't open unnecessary transactions
  # will default to `false` in 4.0
  @impl true
  def prefer_transaction? do
    false
  end

  # 18 is load-bearing: the partitioned traffic tables use the native
  # `uuidv7()` default (20260321170634 dropped Ash's `uuid_generate_v7()`),
  # and AshPostgres's `use_builtin_uuidv7_function?/0` keys off this version
  # so codegen emits `uuidv7()` for `uuid_v7_primary_key` columns instead of
  # the dropped function.
  #
  # Runtime side effect (deliberate, since 2026-08-22): AshPostgres gates
  # `merge_upsert?` on `>= 17`, so every `upsert? true` action
  # (`Accounts.Notification :create`, `Monitoring.InstanceRegistry
  # :heartbeat`) now renders `MERGE … WHEN MATCHED/NOT MATCHED` instead of
  # `INSERT … ON CONFLICT`. Results are identical except under a true
  # insert race on a not-yet-existing key, where MERGE raises a unique
  # violation instead of retrying; both writers here are effectively
  # single-writer per key. `config :ash_postgres, upsert_with_merge?: false`
  # restores the ON CONFLICT path if that ever changes.
  @impl true
  def min_pg_version do
    %Version{major: 18, minor: 0, patch: 0}
  end

  @wait {__MODULE__, :wait_for_connection}
  @in_vain {__MODULE__, :asked_in_vain}

  @doc """
  Whether a query waits for a connection when none is free, which it does
  unless told otherwise. `Alternera.Proxy.DatabaseHealth` turns it off while
  the database is offline: a query then fails at once in place of after ten
  seconds, and whoever asked goes on with what it has, a cache's last value
  or an error. A query whose connection is there runs as always, so the first
  ones after an outage need no signal. Not for raw SQL (`query/3`), whose
  options are its caller's; `read_sql/2` is for a read.
  """
  @spec wait_for_connection(boolean()) :: :ok
  def wait_for_connection(wait?) when is_boolean(wait?) do
    :persistent_term.put(@wait, wait?)

    # Only meanwhile: it runs after every query.
    if wait? do
      :telemetry.detach(@in_vain)
    else
      :telemetry.attach(@in_vain, [:alternera, :repo, :query], &__MODULE__.note_failure/4, nil)
    end

    :ok
  end

  @doc false
  # In the process that asked.
  def note_failure(_event, _measured, %{result: {:error, %DBConnection.ConnectionError{}}}, _),
    do: Process.put(@in_vain, true)

  def note_failure(_event, _measured, _query, _config), do: :ok

  @doc "Whether a query waits for a connection (`wait_for_connection/1`): false while the database is offline."
  @spec waits_for_connection?() :: boolean()
  def waits_for_connection?, do: :persistent_term.get(@wait, true)

  @refuse {__MODULE__, :refused}

  @doc """
  Has every query raise a `DBConnection.ConnectionError` with this message, as
  one does without a database; nil ends it. For a database that is declared
  offline while it still answers: nothing may be saved in it from then on. Raw
  SQL is not refused, for the same reason as above.
  """
  @spec refuse(String.t() | nil) :: :ok
  def refuse(message) when is_binary(message) or is_nil(message) do
    # Every write of a term makes each process look for it: only a change.
    if :persistent_term.get(@refuse, nil) != message, do: :persistent_term.put(@refuse, message)
    :ok
  end

  @impl true
  def default_options(_operation) do
    refused = :persistent_term.get(@refuse, nil)

    if refused do
      Process.put(@in_vain, true)
      raise DBConnection.ConnectionError, refused
    end

    if waits_for_connection?(), do: [], else: [queue: false]
  end

  @doc """
  Whether a query of this process was refused, or got no connection while the
  database was offline, since it was last asked this, and forgets it. Many a caller logs the error and
  goes on with nothing, which then looks like an empty list; a page tells the
  two apart by this.
  """
  @spec asked_in_vain?() :: boolean()
  def asked_in_vain?, do: Process.delete(@in_vain) == true

  # What a cache reads is kept for a start without the database
  # (`Alternera.KeptReads`).
  defoverridable all: 1, all: 2, one: 1, one: 2, exists?: 1, exists?: 2

  @impl true
  def all(queryable, opts \\ []),
    do: KeptReads.through(key(:all, queryable, opts), fn -> super(queryable, opts) end)

  @impl true
  def one(queryable, opts \\ []),
    do: KeptReads.through(key(:one, queryable, opts), fn -> super(queryable, opts) end)

  @impl true
  def exists?(queryable, opts \\ []),
    do: KeptReads.through(key(:exists?, queryable, opts), fn -> super(queryable, opts) end)

  @doc """
  `query/2` for a SELECT that a cache makes: kept as the other reads are, and
  answered at once with an error while the database is offline, where `query/2`
  waits ten seconds for a connection.
  """
  @spec read_sql(iodata(), [term()]) :: {:ok, Postgrex.Result.t()} | {:error, Exception.t()}
  def read_sql(sql, params) do
    KeptReads.through(fn -> {:query, nil, {sql, params}} end, fn ->
      query(sql, params, default_options(:query))
    end)
  rescue
    error in DBConnection.ConnectionError -> {:error, error}
  end

  # Only called for within a read that is kept.
  defp key(way, queryable, opts) do
    fn -> {way, opts[:prefix], SQL.to_sql(:all, __MODULE__, queryable)} end
  end
end
