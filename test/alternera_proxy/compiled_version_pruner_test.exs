defmodule AlterneraProxy.CompiledVersionPrunerTest do
  @moduledoc """
  `CompiledVersionPruner` keeps the newest N compiled versions per kind and
  NEVER deletes the active version or a version pinned on a proxy user, then
  re-derives the status row's available-version lists.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.CompiledVersionPruner
  alias AlterneraProxy.Pipelines.Storage, as: PipelinesStorage
  alias AlterneraProxy.Testing.TestsStorage
  alias AlterneraProxy.Workers.DataCleanupWorker

  defp pipeline_module_name(tenant_id, version),
    do: "AlterneraProxy.CompiledPipelines.Tenant#{String.replace(tenant_id, "-", "")}_v#{version}"

  defp test_module_name(tenant_id, type, version),
    do: "AlterneraProxy.Compiled#{type}.Tenant#{String.replace(tenant_id, "-", "")}_v#{version}"

  defp store_pipeline_versions(tenant_id, versions) do
    Enum.each(versions, fn v ->
      :ok =
        PipelinesStorage.store_bytecode(tenant_id, v, pipeline_module_name(tenant_id, v), <<v>>)

      {:ok, _} = PipelinesStorage.record_successful_compilation(tenant_id, v, 1)
    end)
  end

  defp store_test_versions(tenant_id, type, versions) do
    Enum.each(versions, fn v ->
      :ok =
        TestsStorage.store_bytecode(
          tenant_id,
          v,
          test_module_name(tenant_id, type, v),
          <<v>>,
          nil,
          %{test_type: type}
        )

      {:ok, _} = TestsStorage.record_successful_compilation_by_type(tenant_id, type, v, "h", 1)
    end)
  end

  defp pipeline_versions(tenant_id) do
    {:ok, names} = PipelinesStorage.list_version_names(tenant_id)
    names |> Map.keys() |> Enum.sort()
  end

  defp test_versions(tenant_id, type) do
    {:ok, versions} = TestsStorage.list_versions_by_type(tenant_id, type)
    Enum.sort(versions)
  end

  setup do
    tenant = create_tenant(%{compiled_versions_to_keep: 3})
    %{tenant: tenant}
  end

  describe "prune_pipelines/3" do
    test "keeps the newest N plus the active and pinned versions", %{tenant: tenant} do
      store_pipeline_versions(tenant.id, 1..10)
      {:ok, _} = PipelinesStorage.set_active_version(tenant.id, 2)
      create_proxy_user(tenant, %{compiled_pipelines_version: 5})

      {:ok, pins} = CompiledVersionPruner.pinned_versions(tenant.id)
      assert pins == %{pipelines: [5], mock: [], spy: []}

      assert {:ok, 5} = CompiledVersionPruner.prune_pipelines(tenant.id, 3, pins.pipelines)

      # newest 3 (8, 9, 10) + active 2 + pinned 5
      assert pipeline_versions(tenant.id) == [2, 5, 8, 9, 10]

      # The status row no longer lists the dead versions and the active one is intact.
      {:ok, status} = PipelinesStorage.get_compilation_status(tenant.id)
      assert Enum.sort(status.available_versions) == [2, 5, 8, 9, 10]
      assert status.active_version == 2
    end

    test "is a no-op when nothing exceeds N", %{tenant: tenant} do
      store_pipeline_versions(tenant.id, 1..3)
      assert {:ok, 0} = CompiledVersionPruner.prune_pipelines(tenant.id, 3)
      assert pipeline_versions(tenant.id) == [1, 2, 3]
    end

    test "heals a status row that still lists dead versions even when nothing is deleted",
         %{tenant: tenant} do
      store_pipeline_versions(tenant.id, 1..3)
      # A compile racing an earlier prune rewrote available_versions from its
      # pre-prune read: versions 7 and 8 have no rows.
      {:ok, _} =
        PipelinesStorage.update_compilation_status(tenant.id, %{
          available_versions: [8, 7, 3, 2, 1]
        })

      assert {:ok, 0} = CompiledVersionPruner.prune_pipelines(tenant.id, 3)

      {:ok, status} = PipelinesStorage.get_compilation_status(tenant.id)
      assert Enum.sort(status.available_versions) == [1, 2, 3]
    end
  end

  describe "prune_tests/4" do
    test "prunes per test type, protecting that type's active and pinned versions", %{
      tenant: tenant
    } do
      store_test_versions(tenant.id, :mock, 1..6)
      store_test_versions(tenant.id, :spy, 1..4)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)
      create_proxy_user(tenant, %{mock_version: 2, spy_version: 1})

      {:ok, pins} = CompiledVersionPruner.pinned_versions(tenant.id)
      assert pins == %{pipelines: [], mock: [2], spy: [1]}

      assert {:ok, 2} = CompiledVersionPruner.prune_tests(tenant.id, :mock, 2, pins.mock)
      # newest 2 (5, 6) + active 1 + pinned 2
      assert test_versions(tenant.id, :mock) == [1, 2, 5, 6]
      # spies untouched by the mock prune
      assert test_versions(tenant.id, :spy) == [1, 2, 3, 4]

      assert {:ok, 1} = CompiledVersionPruner.prune_tests(tenant.id, :spy, 2, pins.spy)
      # newest 2 (3, 4) + pinned 1
      assert test_versions(tenant.id, :spy) == [1, 3, 4]

      {:ok, status} = TestsStorage.get_compilation_status(tenant.id)
      assert Enum.sort(status.available_versions_by_type["mock"]) == [1, 2, 5, 6]
      assert Enum.sort(status.available_versions_by_type["spy"]) == [1, 3, 4]
      assert status.active_versions["mock"] == 1
    end

    test "heals a per-type status list that still names dead versions", %{tenant: tenant} do
      store_test_versions(tenant.id, :spy, 1..2)

      {:ok, status} = TestsStorage.get_compilation_status(tenant.id)

      {:ok, _} =
        status
        |> Ash.Changeset.for_update(:update, %{
          available_versions_by_type: %{"spy" => [9, 2, 1], "mock" => [4]}
        })
        |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

      TestsStorage.invalidate_cache(tenant.id)
      assert {:ok, 0} = CompiledVersionPruner.prune_tests(tenant.id, :spy, 3)

      TestsStorage.invalidate_cache(tenant.id)
      {:ok, status} = TestsStorage.get_compilation_status(tenant.id)
      assert Enum.sort(status.available_versions_by_type["spy"]) == [1, 2]
      # the other type's list is not touched by a spy prune
      assert status.available_versions_by_type["mock"] == [4]
    end
  end

  describe "prune_tenant/1" do
    test "applies the tenant's compiled_versions_to_keep to every kind", %{tenant: tenant} do
      store_pipeline_versions(tenant.id, 1..5)
      store_test_versions(tenant.id, :mock, 1..5)
      store_test_versions(tenant.id, :spy, 1..2)

      assert {:ok, %{pipelines: 2, mock: 2, spy: 0}} = CompiledVersionPruner.prune_tenant(tenant)

      assert pipeline_versions(tenant.id) == [3, 4, 5]
      assert test_versions(tenant.id, :mock) == [3, 4, 5]
      assert test_versions(tenant.id, :spy) == [1, 2]
    end

    test "0 disables pruning", %{tenant: tenant} do
      {:ok, tenant} = Tenant.update(tenant, %{compiled_versions_to_keep: 0}, authorize?: false)
      store_pipeline_versions(tenant.id, 1..5)

      assert {:ok, %{pipelines: 0, mock: 0, spy: 0}} = CompiledVersionPruner.prune_tenant(tenant)
      assert pipeline_versions(tenant.id) == [1, 2, 3, 4, 5]
    end

    test "runs from DataCleanupWorker and is counted in its stats", %{tenant: tenant} do
      store_pipeline_versions(tenant.id, 1..4)
      store_test_versions(tenant.id, :spy, 1..4)

      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{
                 args: %{"tenant_id" => tenant.id, "manual_trigger" => true}
               })

      assert stats.compiled_versions_deleted == 2
      assert pipeline_versions(tenant.id) == [2, 3, 4]
      assert test_versions(tenant.id, :spy) == [2, 3, 4]
    end
  end
end
