defmodule AlterneraProxy.DeletedVersionPrunerTest do
  @moduledoc """
  `DeletedVersionPruner` removes the versions of a deleted pipeline or test
  once the tenant's retention has passed, and nothing else: not those of a
  source that exists, of one deleted lately, of a pipeline a release holds
  or a running compiled version may still run, of a disabled tenant, of one
  with an older partition left, or of another tenant.
  """

  # async: false — creates and drops partitions (DDL that locks the parent
  # table for the length of the sandbox transaction) and runs a whole
  # manual cleanup, which drops the tenant's expired partitions.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_user: 1]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.DeletedVersionPruner
  alias AlterneraProxy.Monitoring.CleanupStats
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Period
  alias AlterneraProxy.Pipelines.DeletedNames
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Storage, as: PipelinesStorage
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.Test, as: Mock
  alias AlterneraProxy.Workers.DataCleanupWorker

  # Well past the default retention of four weeks and its margin.
  @old_days 120

  setup do
    {:ok, tenant: create_tenant(%{})}
  end

  defp rename!(pipeline, name) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{name: name}, authorize?: false)
    |> Ash.update!(tenant: pipeline.tenant_id)
  end

  defp destroy!(pipeline) do
    Ash.destroy!(pipeline, authorize?: false, tenant: pipeline.tenant_id)
    pipeline
  end

  defp deleted_pipeline(tenant, name) do
    %{tenant_id: tenant.id, name: name}
    |> insert_pipeline()
    |> rename!(name <> " 2")
    |> destroy!()
  end

  # Moves every version of the source `days` back, or only those of `types`.
  defp age!(table, source_id, days, types \\ ~w(create update destroy)) do
    Repo.query!(
      """
      UPDATE #{table}
      SET version_inserted_at = version_inserted_at - make_interval(days => $2)
      WHERE version_source_id = $1 AND version_action_type = ANY($3)
      """,
      [Ecto.UUID.dump!(source_id), days, types]
    )
  end

  defp count(table, source_id) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM #{table} WHERE version_source_id = $1", [
        Ecto.UUID.dump!(source_id)
      ])

    count
  end

  # A mock created, saved and destroyed as a user does it.
  defp deleted_mock(tenant) do
    user = create_user(%{current_tenant_id: tenant.id})

    mock =
      Mock
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Gone", type: :mock, status_code: 200},
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    mock =
      mock
      |> Ash.Changeset.for_update(:update, %{status_code: 404}, tenant: tenant.id, actor: user)
      |> Ash.update!(tenant: tenant.id)

    mock
    |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, actor: user)
    |> Ash.destroy!(tenant: tenant.id)

    mock.id
  end

  # A compiled pipeline version of the tenant, stored `days` ago.
  defp compiled_version(tenant, version, days) do
    name = "AlterneraProxy.CompiledPipelines.Retention#{System.unique_integer([:positive])}"
    :ok = PipelinesStorage.store_bytecode(tenant.id, version, name, <<version>>)
    {:ok, _status} = PipelinesStorage.record_successful_compilation(tenant.id, version, 1)

    Repo.query!(
      """
      UPDATE compiled_pipeline_modules
      SET inserted_at = inserted_at - make_interval(days => $3)
      WHERE tenant_id = $1 AND version = $2
      """,
      [Ecto.UUID.dump!(tenant.id), version, days]
    )
  end

  describe "prune_tenant/1" do
    test "removes the old versions of a deleted pipeline and a deleted test", %{tenant: tenant} do
      pipeline = deleted_pipeline(tenant, "Gone")
      age!("pipelines_versions", pipeline.id, @old_days)
      test_id = deleted_mock(tenant)
      age!("tests_versions", test_id, @old_days)

      assert count("pipelines_versions", pipeline.id) == 3
      assert count("tests_versions", test_id) == 3

      assert {:ok, %{pipelines: 3, tests: 3}} = DeletedVersionPruner.prune_tenant(tenant)

      assert count("pipelines_versions", pipeline.id) == 0
      assert count("tests_versions", test_id) == 0
      assert DeletedNames.last_name(pipeline.id, tenant.id) == nil
    end

    test "keeps a pipeline that exists, however old its versions", %{tenant: tenant} do
      pipeline =
        %{tenant_id: tenant.id, name: "Here"} |> insert_pipeline() |> rename!("Still here")

      age!("pipelines_versions", pipeline.id, @old_days)

      assert {:ok, %{pipelines: 0, tests: 0}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 2
    end

    test "keeps every version of a pipeline deleted within the retention", %{tenant: tenant} do
      pipeline = deleted_pipeline(tenant, "Lately")
      # Created and saved long ago, deleted now.
      age!("pipelines_versions", pipeline.id, @old_days, ~w(create update))

      assert {:ok, %{pipelines: 0}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 3
      assert DeletedNames.last_name(pipeline.id, tenant.id) == "Lately 2"
    end

    test "keeps a deleted pipeline a release holds, ready or activated", %{tenant: tenant} do
      selected = deleted_pipeline(tenant, "Selected")
      activated = deleted_pipeline(tenant, "Activated")
      free = deleted_pipeline(tenant, "Free")
      for p <- [selected, activated, free], do: age!("pipelines_versions", p.id, @old_days)

      Ash.Seed.seed!(PipelineRelease, %{
        tenant_id: tenant.id,
        number: 1,
        selection: %{selected.id => 1}
      })

      Ash.Seed.seed!(PipelineRelease, %{
        tenant_id: tenant.id,
        number: 2,
        selection: %{},
        items: %{activated.id => 2},
        activated_at: DateTime.utc_now()
      })

      assert {:ok, %{pipelines: 3}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", selected.id) == 3
      assert count("pipelines_versions", activated.id) == 3
      assert count("pipelines_versions", free.id) == 0
    end

    test "leaves another tenant's versions alone", %{tenant: tenant} do
      other = create_tenant(%{})
      pipeline = deleted_pipeline(other, "Elsewhere")
      age!("pipelines_versions", pipeline.id, @old_days)

      assert {:ok, %{pipelines: 0, tests: 0}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 3
    end

    test "a retention of 0 keeps recordings forever, and the versions too", %{tenant: tenant} do
      {:ok, tenant} = Tenant.update(tenant, %{http_exchanges_retention: 0}, authorize?: false)
      pipeline = deleted_pipeline(tenant, "Kept")
      age!("pipelines_versions", pipeline.id, @old_days)

      assert DeletedVersionPruner.cutoffs(tenant) == :keep
      assert {:ok, %{pipelines: 0, tests: 0}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 3
    end

    test "a disabled tenant keeps everything: its partitions are not dropped", %{tenant: tenant} do
      pipeline = deleted_pipeline(tenant, "Paused")
      age!("pipelines_versions", pipeline.id, @old_days)
      {:ok, disabled} = Tenant.update(tenant, %{disabled: true}, authorize?: false)

      assert DeletedVersionPruner.cutoffs(disabled) == :keep
      assert {:ok, %{pipelines: 0, tests: 0}} = DeletedVersionPruner.prune_tenant(disabled)
      assert count("pipelines_versions", pipeline.id) == 3
    end

    test "keeps what a partition that still exists may have recorded", %{tenant: tenant} do
      pipeline = deleted_pipeline(tenant, "Recorded")
      age!("pipelines_versions", pipeline.id, @old_days)
      test_id = deleted_mock(tenant)
      age!("tests_versions", test_id, @old_days)

      # Long expired, and not dropped: a failed drop, a slow cadence.
      period = Period.from_date(:week, Date.add(Date.utc_today(), -(@old_days + 30)))
      :ok = Manager.create_tenant_partition(:pipeline_executions, tenant.id)
      :ok = Manager.create_time_partition(:pipeline_executions, tenant.id, period)

      assert {:ok, %{pipelines: 0, tests: 0}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 3
      assert count("tests_versions", test_id) == 3

      :ok = Manager.drop_time_partition(:pipeline_executions, tenant.id, period)

      assert {:ok, %{pipelines: 3, tests: 3}} = DeletedVersionPruner.prune_tenant(tenant)
    end

    test "keeps a pipeline a running compiled version may hold", %{tenant: tenant} do
      pipeline = deleted_pipeline(tenant, "Compiled")
      age!("pipelines_versions", pipeline.id, @old_days)
      test_id = deleted_mock(tenant)
      age!("tests_versions", test_id, @old_days)

      # Compiled before the pipeline went, and neither active nor pinned.
      compiled_version(tenant, 1, @old_days + 30)
      assert {:ok, %{pipelines: pipelines, tests: tests}} = DeletedVersionPruner.cutoffs(tenant)
      assert pipelines == tests

      {:ok, _status} = PipelinesStorage.set_active_version(tenant.id, 1)

      # A compiled pipeline version says nothing of mocks and spies.
      assert {:ok, %{pipelines: 0, tests: 3}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 3

      # A newer one, compiled after the pipeline went, takes over.
      compiled_version(tenant, 2, 1)
      {:ok, _status} = PipelinesStorage.set_active_version(tenant.id, 2)

      assert {:ok, %{pipelines: 3}} = DeletedVersionPruner.prune_tenant(tenant)
    end

    test "works a backlog off some sources at a time, up to the tick's limit", %{tenant: tenant} do
      pipelines = for n <- 1..5, do: deleted_pipeline(tenant, "Batch #{n}")
      for p <- pipelines, do: age!("pipelines_versions", p.id, @old_days)

      # Two sources a statement, three versions each.
      assert {:ok, %{pipelines: 12}} =
               DeletedVersionPruner.prune_tenant(tenant, batch_size: 2, max_batches: 2)

      assert {:ok, %{pipelines: 3}} = DeletedVersionPruner.prune_tenant(tenant, batch_size: 2)
      assert Enum.map(pipelines, &count("pipelines_versions", &1.id)) == [0, 0, 0, 0, 0]
    end

    test "leaves a source that went without a destroy version", %{tenant: tenant} do
      pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Dropped by hand"})
      Repo.query!("DELETE FROM pipelines WHERE id = $1", [Ecto.UUID.dump!(pipeline.id)])
      age!("pipelines_versions", pipeline.id, @old_days)

      assert {:ok, %{pipelines: 0}} = DeletedVersionPruner.prune_tenant(tenant)
      assert count("pipelines_versions", pipeline.id) == 1
    end
  end

  describe "cutoffs/1" do
    test "are the retention counted back from today with nothing older left", %{tenant: tenant} do
      {:ok, tenant} =
        Tenant.update(
          tenant,
          %{
            http_exchanges_retention: 2,
            pipeline_executions_retention: 2,
            test_executions_retention: 2
          },
          authorize?: false
        )

      assert {:ok, %{pipelines: cutoff, tests: cutoff}} = DeletedVersionPruner.cutoffs(tenant)

      # Weeks by default.
      assert NaiveDateTime.to_date(cutoff) == Date.add(Date.utc_today(), -14)
    end
  end

  test "runs from DataCleanupWorker and is counted in its stats", %{tenant: tenant} do
    pipeline = deleted_pipeline(tenant, "Swept")
    age!("pipelines_versions", pipeline.id, @old_days)

    assert {:ok, stats} =
             DataCleanupWorker.perform(%Oban.Job{
               args: %{"tenant_id" => tenant.id, "manual_trigger" => true}
             })

    assert stats.source_versions_deleted == 3
    assert count("pipelines_versions", pipeline.id) == 0

    assert [%{source_versions_deleted: 3}] =
             Ash.read!(CleanupStats, authorize?: false, tenant: tenant.id)
  end
end
