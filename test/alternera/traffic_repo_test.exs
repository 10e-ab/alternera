defmodule Alternera.TrafficRepoTest do
  # Each test has a connection of its own, outside the sandbox, and writes only
  # to a temporary table.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.TrafficRepo

  defp connect(overrides \\ []) do
    {:ok, config} = TrafficRepo.init(:supervisor, Alternera.Repo.config())

    config =
      config
      |> Keyword.drop([:pool, :name, :telemetry_prefix])
      |> Keyword.merge([pool_size: 1] ++ overrides)

    start_supervised!({Postgrex, config})
  end

  defp setting(conn, name) do
    %{rows: [[value]]} = Postgrex.query!(conn, "SELECT current_setting($1)", [name])
    value
  end

  # What the server gives a connection that asks for nothing.
  defp server_default(conn) do
    %{rows: [[value]]} =
      Postgrex.query!(
        conn,
        "SELECT reset_val FROM pg_settings WHERE name = 'default_toast_compression'",
        []
      )

    value
  end

  test "a connection stores large values with lz4 and does not wait for the WAL flush" do
    conn = connect()

    assert setting(conn, "default_toast_compression") == "lz4"
    assert setting(conn, "synchronous_commit") == "off"

    Postgrex.query!(conn, "CREATE TEMP TABLE bodies (body text)", [])
    Postgrex.query!(conn, "INSERT INTO bodies VALUES (repeat('a recorded body ', 1000))", [])

    assert %{rows: [["lz4"]]} =
             Postgrex.query!(conn, "SELECT pg_column_compression(body) FROM bodies", [])
  end

  test "a server without the method keeps its default, and the connection works" do
    conn = connect(after_connect: {TrafficRepo, :set_compression, ["not_a_method"]})

    assert setting(conn, "default_toast_compression") == server_default(conn)
    assert setting(conn, "synchronous_commit") == "off"
  end

  test "a method already in use is not set again" do
    conn = connect()

    # A LOCAL value ends with its transaction, unless the statement set it for
    # the session as well.
    {:ok, :ok} =
      Postgrex.transaction(conn, fn tx ->
        Postgrex.query!(tx, "SET LOCAL default_toast_compression = 'pglz'", [])
        TrafficRepo.set_compression(tx, "pglz")
      end)

    assert setting(conn, "default_toast_compression") == "lz4"
  end

  test "a failed statement is logged and does not raise" do
    Alternera.LogLevelHelpers.raise_module_level(TrafficRepo, :warning)
    conn = connect()

    log =
      capture_log(fn ->
        Postgrex.transaction(conn, fn tx ->
          {:error, _} = Postgrex.query(tx, "SELECT no_such_column", [])
          assert :ok = TrafficRepo.set_compression(tx, "pglz")
        end)
      end)

    assert log =~ "Could not choose pglz compression"
    assert setting(conn, "default_toast_compression") == "lz4"
  end

  test "an after_connect in the configuration is kept" do
    mine = {__MODULE__, :mine, []}
    assert {:ok, config} = TrafficRepo.init(:supervisor, after_connect: mine)
    assert config[:after_connect] == mine
  end
end
