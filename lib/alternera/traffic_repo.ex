defmodule Alternera.TrafficRepo do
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

  ## Compression

  Each connection also asks PostgreSQL to compress large values with lz4, which
  costs the server much less CPU than its older default, pglz. The switch is a
  statement run after connecting, not a connection parameter: a server built
  without lz4 refuses a connection that names it as a parameter.
  """

  use Ecto.Repo,
    otp_app: :alternera,
    adapter: Ecto.Adapters.Postgres

  require Logger

  # Changes nothing where the server has no such method, or uses it already
  # (the setting can be read-only there).
  @set_compression """
  SELECT set_config('default_toast_compression', $1::text, false)
  FROM pg_settings
  WHERE name = 'default_toast_compression'
    AND $1::text = ANY(enumvals)
    AND setting <> $1::text
  """

  @doc """
  Returns connection options with synchronous_commit disabled and lz4
  compression chosen on each new connection.
  """
  def init(_type, config) do
    # Add synchronous_commit=off to connection parameters
    parameters = Keyword.get(config, :parameters, [])
    updated_parameters = Keyword.put(parameters, :synchronous_commit, "off")

    {:ok,
     config
     |> Keyword.put(:parameters, updated_parameters)
     |> Keyword.put_new(:after_connect, {__MODULE__, :set_compression, ["lz4"]})}
  end

  @doc """
  Makes `conn` compress the large values it stores with `method`, if the server
  has it. A failure is logged and leaves the server's default: recording works
  with either.
  """
  def set_compression(conn, method) do
    case Postgrex.query(conn, @set_compression, [method]) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Could not choose #{method} compression for a recording connection, " <>
            "keeping the server's default: #{Exception.message(error)}"
        )

        :ok
    end
  end
end
