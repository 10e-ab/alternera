defmodule AlterneraProxy.SearchRepo do
  @moduledoc """
  Database repository for search queries with a dedicated connection pool.

  Uses a separate, small pool (3 connections) so long-running search queries
  don't starve the main `Repo` pool used by the rest of the application.

  Configured with a PostgreSQL `statement_timeout` (30s by default,
  `SEARCH_STATEMENT_TIMEOUT_MS` in the environment) so PostgreSQL cancels a
  search query that runs too long. The pool is shared by every tenant, so the
  timeout is instance-wide: it bounds how long one search can hold one of the
  pool's few connections.

  ## How it works

  - Ash queries: `SearchLive` sets `Ash.Query.set_context(%{data_layer: %{repo: SearchRepo}})`
    which AshSql picks up via `dynamic_repo/3`.
  - Timeline queries (raw Ecto): `Timeline.repo()` returns `SearchRepo` by default.

  ## Migrations

  This repo shares the same physical database as `Repo` and has no schema of its own.
  Migrations should never be run against this repo directly. The `statement_timeout`
  and pool size are set via `init/2` and config, not via migrations.
  """

  use AshPostgres.Repo,
    otp_app: :alternera_proxy

  @impl true
  def installed_extensions do
    ["ash-functions", "citext"]
  end

  @impl true
  def prefer_transaction? do
    false
  end

  # Same physical database as `Repo` — keep one declared floor.
  @impl true
  def min_pg_version, do: AlterneraProxy.Repo.min_pg_version()

  @default_statement_timeout_ms 30_000

  # Headroom the client-side query timeout keeps over `statement_timeout`, so
  # PostgreSQL cancels a slow query (a clean `query_canceled` error) before
  # DBConnection gives up on it.
  @client_timeout_headroom_ms 5_000

  @doc """
  The PostgreSQL `statement_timeout` (ms) set on every search connection:
  `:statement_timeout_ms` in this repo's config, else 30 000.
  """
  def statement_timeout_ms do
    :alternera_proxy
    |> Application.get_env(__MODULE__, [])
    |> statement_timeout_ms()
  end

  defp statement_timeout_ms(config),
    do: Keyword.get(config, :statement_timeout_ms, @default_statement_timeout_ms)

  @doc """
  The repo's default query `:timeout` (ms): `statement_timeout_ms/0` plus
  headroom, so PostgreSQL cancels a query before the client gives up on it.
  `init/2` sets it on the repo config, so every query on this repo gets it
  without passing `timeout:`, Ash reads included (AshPostgres passes no
  timeout of its own to Ecto).
  """
  def query_timeout_ms, do: query_timeout_ms(statement_timeout_ms())

  defp query_timeout_ms(statement_timeout_ms),
    do: statement_timeout_ms + @client_timeout_headroom_ms

  @doc """
  Sets `statement_timeout` on each new connection so PostgreSQL cancels
  queries that run longer than `statement_timeout_ms/0`, and the repo's default
  query `:timeout` to `query_timeout_ms/0` (Ecto's own default is 15 s, which
  would cut a search off before PostgreSQL does). An explicit `:timeout` in the
  config wins.
  """
  @impl true
  def init(_type, config) do
    statement_timeout_ms = statement_timeout_ms(config)

    parameters =
      config
      |> Keyword.get(:parameters, [])
      |> Keyword.put(:statement_timeout, "#{statement_timeout_ms}ms")

    {:ok,
     config
     |> Keyword.put(:parameters, parameters)
     |> Keyword.put_new(:timeout, query_timeout_ms(statement_timeout_ms))}
  end
end
