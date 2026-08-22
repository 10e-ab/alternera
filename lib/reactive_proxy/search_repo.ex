defmodule ReactiveProxy.SearchRepo do
  @moduledoc """
  Database repository for search queries with a dedicated connection pool.

  Uses a separate, small pool (3 connections) so long-running search queries
  don't starve the main `Repo` pool used by the rest of the application.

  Configured with a higher PostgreSQL `statement_timeout` (30s vs default)
  to allow complex search queries more time to complete.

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
    otp_app: :reactive_proxy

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
  def min_pg_version, do: ReactiveProxy.Repo.min_pg_version()

  @doc """
  Sets `statement_timeout` on each new connection so PostgreSQL cancels
  queries that run longer than 30 seconds.
  """
  @impl true
  def init(_type, config) do
    parameters = Keyword.get(config, :parameters, [])
    updated_parameters = Keyword.put(parameters, :statement_timeout, "30s")
    {:ok, Keyword.put(config, :parameters, updated_parameters)}
  end
end
