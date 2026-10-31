defmodule AlterneraProxy.Partition.RowCountsTest do
  # async: false — the rows must commit for Postgres to count them, so this
  # runs outside the sandbox, on a table of its own.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Partition.RowCounts
  alias AlterneraProxy.Repo
  alias Ecto.Adapters.SQL.Sandbox

  test "a table never analysed counts its committed rows" do
    table = "row_counts_test_#{System.unique_integer([:positive])}"

    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("CREATE TABLE #{table} (id integer)")

      try do
        Repo.query!("INSERT INTO #{table} SELECT generate_series(1, 3)")

        assert %{rows: [[-1.0]]} =
                 Repo.query!("SELECT reltuples::float FROM pg_class WHERE relname = $1", [table])

        assert until_counted(table) == {:ok, 3}
        assert {:ok, [[^table, 3, _bytes]]} = RowCounts.partitions(table)
      after
        Repo.query!("DROP TABLE #{table}")
      end
    end)
  end

  test "exactly/1 leaves a name no wildcards" do
    assert RowCounts.exactly("http_exchanges_100%") == "http\\_exchanges\\_100\\%"
  end

  # Postgres publishes a backend's counts within a few seconds.
  defp until_counted(table, attempts \\ 60) do
    case RowCounts.total(table) do
      {:ok, 0} when attempts > 0 ->
        Process.sleep(100)
        until_counted(table, attempts - 1)

      result ->
        result
    end
  end
end
