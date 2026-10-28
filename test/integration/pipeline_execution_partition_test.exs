defmodule AlterneraProxy.Integration.PipelineExecutionPartitionTest do
  @moduledoc """
  A pipeline_executions row created through its Ash resource lands in its tenant's
  current week partition. The Manager lifecycle for this table is covered with
  every other table type in `PartitionManagerTableTypesTest`, and the names in
  `Contract.PartitionNamingTableTypesTest`.
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Partition.{Manager, Naming}
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor

  setup do
    system_actor = SystemActor.new()

    # Create a test tenant
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Partition Test Tenant #{System.unique_integer()}"
      })
      |> Ash.create(actor: system_actor)

    # Create a test pipeline using Ash with system actor
    {:ok, pipeline} =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        AlterneraProxy.PipelineFactory.with_steps(%{
          name: "Test Pipeline #{System.unique_integer()}",
          enabled: true,
          priority: 1,
          host_pattern: "example.com",
          tenant_id: tenant.id,
          conditions: [],
          request_transformations: [],
          response_transformations: []
        }),
        actor: system_actor,
        tenant: tenant.id
      )
      |> Ash.create(actor: system_actor, tenant: tenant.id)

    # Get current week info
    {year, week} = Naming.current_week()

    %{
      tenant: tenant,
      tenant_id: tenant.id,
      pipeline: pipeline,
      pipeline_id: pipeline.id,
      year: year,
      week: week,
      system_actor: system_actor
    }
  end

  describe "insert routes to correct week partition based on inserted_at" do
    test "execution with current timestamp lands in current week partition", %{
      tenant_id: tenant_id,
      pipeline_id: pipeline_id,
      year: year,
      week: week,
      system_actor: system_actor
    } do
      # Ensure partitions exist
      :ok = Manager.create_tenant_partition(:pipeline_executions, tenant_id)
      :ok = Manager.create_week_partition(:pipeline_executions, tenant_id, year, week)

      # Create execution via Ash
      {:ok, execution} =
        PipelineExecution
        |> Ash.Changeset.for_create(
          :create,
          %{
            pipeline_id: pipeline_id,
            tenant_id: tenant_id,
            method: "GET",
            original_url: "https://example.com/test",
            success: true,
            conditions_matched: true,
            execution_time_us: 1500
          },
          actor: system_actor,
          tenant: tenant_id
        )
        |> Ash.create(actor: system_actor, tenant: tenant_id)

      # Verify the record exists in the week partition
      week_partition = Naming.week_partition_name(:pipeline_executions, tenant_id, year, week)

      {:ok, %{rows: rows}} =
        Repo.query(
          "SELECT id FROM #{week_partition} WHERE id = $1",
          [Ecto.UUID.dump!(execution.id)]
        )

      assert length(rows) == 1
    end
  end
end
