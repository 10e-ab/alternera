defmodule Alternera.Repo do
  use AshPostgres.Repo,
    otp_app: :alternera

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

  @doc """
  Whether a query waits for a connection when none is free, which it does
  unless told otherwise. `Alternera.Proxy.DatabaseHealth` turns it off while
  the database is offline: a query then fails at once in place of after ten
  seconds, and whoever asked goes on with what it has, a cache's last value
  or an error. A query whose connection is there runs as always, so the first
  ones after an outage need no signal. Not for raw SQL (`query/3`), whose
  options are its caller's.
  """
  @spec wait_for_connection(boolean()) :: :ok
  def wait_for_connection(wait?) when is_boolean(wait?),
    do: :persistent_term.put(@wait, wait?)

  @doc "Whether a query waits for a connection (`wait_for_connection/1`): false while the database is offline."
  @spec waits_for_connection?() :: boolean()
  def waits_for_connection?, do: :persistent_term.get(@wait, true)

  @impl true
  def default_options(_operation) do
    if waits_for_connection?(), do: [], else: [queue: false]
  end
end
