defmodule AlterneraProxy.DeletedVersionPruner do
  @moduledoc """
  Removes the versions of deleted pipelines, mocks and spies once nothing
  recorded can still point at them.

  A version table (`pipelines_versions`, `tests_versions`) has no foreign
  key to its source, so a destroy leaves every version behind and writes
  one more. That is wanted for a while: a recorded exchange or execution
  names the revision its pipeline ran at and reads it back from the
  versions (`Pipelines.Revisions`), and a deleted pipeline's name comes
  from them (`Pipelines.DeletedNames`). Nothing bounded it, though: a
  tenant that creates and deletes pipelines all day (the System Test
  tenant, a client of the API) kept every one of them for good, 658,556
  rows and 1.4 GB on one test server.

  ## What goes

  The versions of a source go, all of them in one statement, when all of
  these hold:

    * its source row no longer exists (a pipeline or a test that exists
      keeps its whole history);
    * it has a `destroy` version older than the cutoff, and no version at
      or after the cutoff, so a source deleted yesterday keeps its old
      versions until the destroy has aged too. A source whose row went
      without a destroy version (a hand-run SQL delete) is not found, and
      keeps its versions;
    * for a pipeline, no release of the tenant names it in its `selection`
      or its `items`: a release reads its pipelines back at their
      revisions, a deleted one too.

  ## The cutoff

  What can name a deleted source are the tenant's recordings: exchanges,
  pipeline executions, test executions and pipeline test runs, each in
  partitions the partition cleanup drops by the tenant's retention. The
  cutoff is the earliest of:

    * the longest of those retentions, counted back from today. With
      per-table retention not licensed, every table goes by
      `http_exchanges_retention`, as in `PartitionCleanupWorker`. A
      retention of 0 keeps recordings forever, and then versions are kept
      forever too;
    * the day before the oldest partition of those tables that still
      exists, whatever the retention says: the partition cleanup runs on
      a cadence of its own (up to 168 hours) and a drop can fail;
    * for pipelines, an hour before the oldest compiled version that can
      still run, the tenant's active one and those pinned on a proxy user:
      a compiled version keeps running the pipelines it was compiled from,
      deleted since or not, and its exchanges name them. A stored version
      that is neither is not counted; activating one later runs deleted
      pipelines whose versions may be gone.

  A disabled tenant keeps everything: the partition cleanup does not visit
  it, so its recordings stay. So does a tenant whose partitions or
  compiled versions cannot be read (logged).

  What does not hold a version back: a store of a deleted pipeline that
  outlives the cutoff is then listed by the pipeline's id, not its name.

  Called by `AlterneraProxy.Workers.DataCleanupWorker` on its per-tenant
  tick. The deleted sources are found through the partial index on each
  table's `destroy` versions, so the versions of what exists are never
  read. They go 1000 sources at a time, at most 200 times per table and
  tick, so a backlog is worked off over a few ticks.
  """

  use Boundary, top_level?: true, deps: [AlterneraProxy], exports: :all

  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Period
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Settings.Defaults
  alias Ecto.Adapters.SQL

  @batch_size 1000
  @max_batches 200
  # A batch reads through an index and deletes a few thousand rows; the
  # default of 15 seconds is short for one on a busy table.
  @timeout :timer.seconds(60)

  @retention_fields [
    :http_exchanges_retention,
    :pipeline_executions_retention,
    :test_executions_retention
  ]

  # The partitioned tables whose rows name a pipeline or a test.
  @recordings [
    :http_exchanges,
    :pipeline_executions,
    :test_executions,
    :pipeline_test_runs,
    :pipeline_test_results
  ]

  # Names a pipeline a release still holds, deleted or not.
  @released """
  AND NOT EXISTS (
    SELECT 1 FROM pipeline_releases r
    WHERE r.tenant_id = v.tenant_id
      AND (r.selection ? v.version_source_id::text OR r.items ? v.version_source_id::text)
  )
  """

  @tables [
    pipelines: {"pipelines_versions", "pipelines", @released},
    tests: {"tests_versions", "tests", ""}
  ]

  @type stats :: %{pipelines: non_neg_integer(), tests: non_neg_integer()}
  @type cutoffs :: %{pipelines: NaiveDateTime.t(), tests: NaiveDateTime.t()}

  @doc """
  Removes the tenant's expired versions of deleted pipelines and tests.

  `{:ok, stats}` with the rows removed per table. A table whose delete
  fails is logged and counted as what it removed until then; the other
  still runs. `opts[:batch_size]` (sources per statement) and
  `opts[:max_batches]` are for tests.
  """
  @spec prune_tenant(Tenant.t(), keyword()) :: {:ok, stats()}
  def prune_tenant(%Tenant{} = tenant, opts \\ []) do
    case cutoffs(tenant) do
      :keep ->
        {:ok, %{pipelines: 0, tests: 0}}

      {:ok, cutoffs} ->
        size = Keyword.get(opts, :batch_size, @batch_size)
        batches = Keyword.get(opts, :max_batches, @max_batches)
        tenant_id = Ecto.UUID.dump!(tenant.id)

        {:ok,
         Map.new(@tables, fn {kind, table} ->
           {kind, delete(table, tenant_id, Map.fetch!(cutoffs, kind), size, batches, 0)}
         end)}
    end
  end

  @doc """
  The instants before which a deleted pipeline's and a deleted test's
  versions have expired for `tenant`, or `:keep` when nothing of the tenant
  may go (see the module documentation).
  """
  @spec cutoffs(Tenant.t()) :: {:ok, cutoffs()} | :keep
  def cutoffs(%Tenant{disabled: true}), do: :keep

  def cutoffs(%Tenant{} = tenant) do
    with {:ok, retained} <- retention_cutoff(tenant),
         {:ok, recorded} <- oldest_recording(tenant.id),
         {:ok, compiled} <- oldest_running_compiled(tenant.id) do
      tests = earliest([retained, recorded])
      {:ok, %{tests: tests, pipelines: earliest([tests, compiled])}}
    end
  end

  defp earliest(instants) do
    instants |> Enum.reject(&is_nil/1) |> Enum.min(NaiveDateTime)
  end

  defp retention_cutoff(tenant) do
    interval = Tenant.effective_partition_interval(tenant)

    fields =
      if Licensing.feature_enabled?(:advanced_retention),
        do: @retention_fields,
        else: [:http_exchanges_retention]

    retentions =
      Enum.map(fields, &(Map.get(tenant, &1) || Defaults.retention_default_for(interval)))

    if Enum.any?(retentions, &(&1 <= 0)) do
      :keep
    else
      {:ok, retentions |> Enum.max() |> Period.retention_cutoff(interval) |> midnight()}
    end
  end

  # The day before the oldest partition that still exists: what was
  # deleted before it can be on no recording. The day covers an exchange
  # that was under way when its pipeline went.
  defp oldest_recording(tenant_id) do
    @recordings
    |> Enum.filter(&Manager.parent_table_exists?/1)
    |> Enum.reduce_while({:ok, []}, fn table_type, {:ok, starts} ->
      case Manager.list_partitions(table_type, tenant_id) do
        {:ok, partitions} ->
          {:cont,
           {:ok, for(%{period: %Period{start_date: date}} <- partitions, do: date) ++ starts}}

        # Logged by `Manager.list_partitions/2`.
        {:error, _error} ->
          {:halt, :keep}
      end
    end)
    |> case do
      {:ok, []} -> {:ok, nil}
      {:ok, starts} -> {:ok, starts |> Enum.min(Date) |> Date.add(-1) |> midnight()}
      :keep -> :keep
    end
  end

  # An hour before the oldest compiled pipeline version that can still
  # run was stored: what was deleted before it is not in it. The hour
  # covers a compile that read its pipelines before one of them went.
  defp oldest_running_compiled(tenant_id) do
    sql = """
    SELECT min(m.inserted_at)
    FROM compiled_pipeline_modules m
    WHERE m.tenant_id = $1
      AND (
        m.version IN (
          SELECT s.active_version FROM pipeline_compilation_status s WHERE s.tenant_id = $1
        )
        OR m.version IN (
          SELECT u.compiled_pipelines_version FROM proxy_users u
          WHERE u.tenant_id = $1 AND u.compiled_pipelines_version > 0
        )
      )
    """

    case SQL.query(Repo, sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: [[nil]]}} ->
        {:ok, nil}

      {:ok, %{rows: [[%NaiveDateTime{} = stored]]}} ->
        {:ok, NaiveDateTime.add(stored, -1, :hour)}

      {:error, error} ->
        Logger.error(
          "Failed to read the running compiled versions of tenant #{tenant_id}, " <>
            "its versions are kept: #{inspect(error)}"
        )

        :keep
    end
  end

  defp midnight(date), do: NaiveDateTime.new!(date, ~T[00:00:00])

  defp delete(_table, _tenant_id, _cutoff, _size, 0, total), do: total

  # Starts from the destroy versions, which only a deleted source has, so
  # the versions of the sources that exist are not read at all.
  defp delete({versions, source, held} = table, tenant_id, cutoff, size, batches, total) do
    sql = """
    WITH gone AS (
      SELECT DISTINCT v.version_source_id
      FROM #{versions} v
      WHERE v.tenant_id = $1
        AND v.version_action_type = 'destroy'
        AND v.version_inserted_at < $2
        AND NOT EXISTS (SELECT 1 FROM #{source} s WHERE s.id = v.version_source_id)
        AND NOT EXISTS (
          SELECT 1 FROM #{versions} n
          WHERE n.version_source_id = v.version_source_id AND n.version_inserted_at >= $2
        )
        #{held}
      LIMIT $3
    )
    DELETE FROM #{versions} d USING gone WHERE d.version_source_id = gone.version_source_id
    """

    case SQL.query(Repo, sql, [tenant_id, cutoff, size], timeout: @timeout) do
      {:ok, %{num_rows: 0}} ->
        total

      {:ok, %{num_rows: rows}} ->
        delete(table, tenant_id, cutoff, size, batches - 1, total + rows)

      {:error, error} ->
        Logger.error(
          "Failed to remove expired rows of #{versions} for tenant " <>
            "#{Ecto.UUID.load!(tenant_id)}: #{inspect(error)}"
        )

        total
    end
  end
end
