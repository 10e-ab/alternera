defmodule AlterneraProxy.TrafficRepo do
  @moduledoc """
  Database repository optimized for high-throughput traffic data inserts.

  Uses `synchronous_commit = off` for faster inserts by not waiting for WAL flush.
  Safe for append-only traffic tables (http_exchanges, websocket_messages, etc.)
  where losing up to ~600ms of data on PostgreSQL crash is acceptable.

  ## Usage

  Use this repo for traffic data inserts:

      TrafficRepo.insert(changeset)
      TrafficRepo.insert_all("http_exchanges", records)

  Use the regular `Repo` for critical data (users, settings, tenants).

  ## Safety

  - No data corruption risk (unlike fsync=off)
  - Database always recovers to consistent state
  - Only unflushed transactions are lost on crash (~600ms window)

  See: https://www.postgresql.org/docs/current/wal-async-commit.html
  """

  use Ecto.Repo,
    otp_app: :alternera_proxy,
    adapter: Ecto.Adapters.Postgres

  @doc """
  Returns connection options with synchronous_commit disabled.
  """
  def init(_type, config) do
    # Add synchronous_commit=off to connection parameters
    parameters = Keyword.get(config, :parameters, [])
    updated_parameters = Keyword.put(parameters, :synchronous_commit, "off")

    {:ok, Keyword.put(config, :parameters, updated_parameters)}
  end
end
