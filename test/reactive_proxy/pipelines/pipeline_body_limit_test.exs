defmodule ReactiveProxy.Pipelines.PipelineBodyLimitTest do
  @moduledoc """
  The pipeline's body limit: `body_max_bytes` (unset by default, 1 to
  16 MiB) and `over_limit` (`"refuse"` by default, or `"bypass"`), on
  create and update and as arguments of the `:validate` and `:preview`
  actions.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias Ash.Resource.Info
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.TestHelpers

  @ceiling 16_777_216

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant, pipeline: insert_pipeline(%{tenant_id: tenant.id})}
  end

  defp make(tenant, attrs) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "limit.example.test"
        },
        attrs
      )

    Pipeline
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false, tenant: tenant.id)
    |> Ash.create(tenant: tenant.id)
  end

  defp change(pipeline, tenant, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false, tenant: tenant.id)
    |> Ash.update(tenant: tenant.id)
  end

  test "defaults: no limit, refuse", %{tenant: tenant} do
    assert {:ok, pipeline} = make(tenant, %{})
    assert pipeline.body_max_bytes == nil
    assert pipeline.over_limit == "refuse"
  end

  test "create accepts the bounds and refuses outside them", %{tenant: tenant} do
    for ok <- [1, @ceiling] do
      assert {:ok, p} = make(tenant, %{body_max_bytes: ok})
      assert p.body_max_bytes == ok
    end

    for bad <- [0, @ceiling + 1] do
      assert {:error, _} = make(tenant, %{body_max_bytes: bad})
    end
  end

  test "update accepts the bounds and refuses outside them", %{tenant: tenant, pipeline: pipeline} do
    for ok <- [1, @ceiling] do
      assert {:ok, p} = change(pipeline, tenant, %{body_max_bytes: ok})
      assert p.body_max_bytes == ok
    end

    for bad <- [0, @ceiling + 1] do
      assert {:error, _} = change(pipeline, tenant, %{body_max_bytes: bad})
    end
  end

  test "over_limit accepts bypass and refuses drop, on create and update", %{
    tenant: tenant,
    pipeline: pipeline
  } do
    assert {:ok, %{over_limit: "bypass"}} = make(tenant, %{over_limit: "bypass"})
    assert {:ok, %{over_limit: "bypass"}} = change(pipeline, tenant, %{over_limit: "bypass"})
    assert {:error, _} = make(tenant, %{over_limit: "drop"})
    assert {:error, _} = change(pipeline, tenant, %{over_limit: "drop"})
  end

  test "the validate and preview actions take both as arguments", %{tenant: tenant} do
    for action <- [:validate, :preview] do
      arguments = Info.action(Pipeline, action).arguments |> Enum.map(& &1.name)
      assert :body_max_bytes in arguments
      assert :over_limit in arguments
    end

    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    input =
      Pipeline
      |> Ash.ActionInput.for_action(
        :validate,
        %{
          host_pattern: "limit.example.test",
          body_max_bytes: 1024,
          over_limit: "bypass"
        },
        actor: actor,
        tenant: tenant.id
      )

    assert {:ok, _} = Ash.run_action(input)
  end
end
