defmodule AlterneraProxy.Pipelines.PipelineBodyLimitTest do
  @moduledoc """
  The pipeline's body limit: `body_max_bytes` (unset by default, 0 for no
  limit, else at least 1 byte, no maximum) and `over_limit` (`"refuse"` by
  default, or `"bypass"`, with any limit), on
  create and update and as arguments of the `:validate` and `:preview`
  actions.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers
  alias Ash.Resource.Info

  @in_memory 16_777_216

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

  test "create takes 0 (no limit) and any size, and refuses a negative one", %{tenant: tenant} do
    for ok <- [0, 1, @in_memory, @in_memory + 1, 10 * 1_073_741_824] do
      assert {:ok, p} = make(tenant, %{body_max_bytes: ok})
      assert p.body_max_bytes == ok
    end

    assert {:error, _} = make(tenant, %{body_max_bytes: -1})
  end

  test "update takes 0 and any size, and refuses a negative one", %{
    tenant: tenant,
    pipeline: pipeline
  } do
    for ok <- [0, 1, @in_memory + 1] do
      assert {:ok, p} = change(pipeline, tenant, %{body_max_bytes: ok})
      assert p.body_max_bytes == ok
    end

    assert {:error, _} = change(pipeline, tenant, %{body_max_bytes: -1})
  end

  # Bypassing a body over the limit sends on what was read of it from the
  # spool's file, so any limit may bypass; at 0 the hold is the instance's
  # ceiling, past which the codec refuses whatever over_limit says.
  test "bypass takes any limit, 0 and one above 16 MiB included", %{
    tenant: tenant,
    pipeline: pipeline
  } do
    for limit <- [0, @in_memory, @in_memory + 1] do
      assert {:ok, %{over_limit: "bypass"}} =
               make(tenant, %{body_max_bytes: limit, over_limit: "bypass"})
    end

    {:ok, large} = change(pipeline, tenant, %{body_max_bytes: @in_memory + 1})
    assert {:ok, %{over_limit: "bypass"}} = change(large, tenant, %{over_limit: "bypass"})

    {:ok, unlimited} = change(pipeline, tenant, %{body_max_bytes: 0})
    assert {:ok, %{over_limit: "bypass"}} = change(unlimited, tenant, %{over_limit: "bypass"})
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
