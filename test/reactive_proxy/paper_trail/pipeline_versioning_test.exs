defmodule ReactiveProxy.PaperTrail.PipelineVersioningTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers
  require Ash.Query

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Pipeline.Version, as: PipelineVersion

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  describe "create action" do
    test "creates a version record on pipeline creation", %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline(tenant, user)

      versions = list_versions(pipeline.id, tenant.id)
      assert length(versions) == 1

      version = hd(versions)
      assert version.version_action_type == :create
      assert version.version_action_name == :create
      assert version.user_id == user.id
      assert version.changes["name"] == pipeline.name
      assert version.changes["host_pattern"] == "^example\\.com$"
    end
  end

  describe "update action" do
    test "creates a version record on pipeline update with changed fields", %{
      tenant: tenant,
      user: user
    } do
      {:ok, pipeline} = create_pipeline(tenant, user)

      {:ok, _updated} =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{priority: 50, description: "Updated pipeline"},
          tenant: tenant.id,
          actor: user
        )
        |> Ash.update(tenant: tenant.id)

      versions = list_versions(pipeline.id, tenant.id)
      assert length(versions) == 2

      [update_version | _] = versions
      assert update_version.version_action_type == :update
      assert update_version.changes["priority"] == 50
      assert update_version.changes["description"] == "Updated pipeline"
    end

    test "captures JSONB field changes (conditions, transformations)", %{
      tenant: tenant,
      user: user
    } do
      {:ok, pipeline} = create_pipeline(tenant, user)

      new_conditions = [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}]

      {:ok, _updated} =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{conditions: new_conditions},
          tenant: tenant.id,
          actor: user
        )
        |> Ash.update(tenant: tenant.id)

      versions = list_versions(pipeline.id, tenant.id)
      [update_version | _] = versions
      assert update_version.changes["conditions"] == new_conditions
    end
  end

  describe "destroy action" do
    test "creates a version record on pipeline deletion", %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline(tenant, user)
      pipeline_id = pipeline.id

      pipeline
      |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, actor: user)
      |> Ash.destroy!(tenant: tenant.id)

      versions = list_versions(pipeline_id, tenant.id)
      destroy_version = Enum.find(versions, &(&1.version_action_type == :destroy))
      assert destroy_version != nil
    end
  end

  describe "actor tracking" do
    test "version records the actor who made the change", %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline(tenant, user)

      versions = list_versions(pipeline.id, tenant.id)
      [version] = versions
      assert version.user_id == user.id
    end
  end

  # Helpers

  defp create_pipeline(tenant, user) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "^example\\.com$",
        priority: 100,
        enabled: true
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end

  defp list_versions(source_id, tenant_id) do
    PipelineVersion
    |> Ash.Query.filter(version_source_id == ^source_id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.read!(authorize?: false, tenant: tenant_id)
  end
end
