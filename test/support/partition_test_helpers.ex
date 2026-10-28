defmodule AlterneraProxy.PartitionTestHelpers do
  @moduledoc """
  Helpers for tests that assert on the contents of a table type's top-level
  default partition.

  ## Why a test must establish "default partition is empty" itself

  The test DB's default partitions are not guaranteed empty. `http_exchanges`
  rows are written by `ExchangeBuffer` through `TrafficRepo`; in a test that
  has not checked out the TrafficRepo sandbox those writes fail with
  `DBConnection.OwnershipError`, which `RecordingRetry` classifies as
  retriable, so the rows stay in the buffer. When `test_helper.exs`'s
  `after_suite` flips the sandbox to `:auto`, the retained rows commit — by
  then their tenant has been rolled back, so they land in the default
  partition as orphans (roughly one per `mix test` run). `test_helper.exs`
  purges such orphan rows at suite boot; this helper additionally makes each
  test's precondition independent of whatever the DB holds.
  """

  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Repo

  @doc """
  Deletes every row in `table_type`'s top-level default partition.

  Only valid under the ExUnit sandbox (`AlterneraProxy.DataCase`): the DELETE
  runs inside the test's sandbox transaction and is rolled back at test exit,
  so committed leftovers in the DB are untouched.
  """
  @spec clear_default_partition!(Naming.table_type()) :: :ok
  def clear_default_partition!(table_type) do
    default = Naming.default_partition(table_type)
    {:ok, _} = Repo.query("DELETE FROM #{default}", [], timeout: 60_000)
    :ok
  end
end
