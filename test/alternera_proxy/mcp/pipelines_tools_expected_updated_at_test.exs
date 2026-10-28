defmodule AlterneraProxy.Mcp.PipelinesToolsExpectedUpdatedAtTest do
  @moduledoc """
  `update_pipeline`'s `expected_updated_at`: a stale write says `stale` and
  names the current `updated_at`; a matching one goes through.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, actor: actor, pipeline: pipeline}
  end

  defp run(args, tenant, actor) do
    PipelinesTools
    |> Ash.ActionInput.for_action(:update_pipeline, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "the current updated_at lets the update through", ctx do
    args = %{
      pipeline_id: ctx.pipeline.id,
      name: "q",
      expected_updated_at: DateTime.to_iso8601(ctx.pipeline.updated_at)
    }

    assert {:ok, %{name: "q"}} = run(args, ctx.tenant, ctx.actor)
  end

  test "a stale one is refused with `stale`, the current updated_at and who", ctx do
    {:ok, %{updated_at: current}} =
      run(%{pipeline_id: ctx.pipeline.id, name: "q"}, ctx.tenant, ctx.actor)

    args = %{
      pipeline_id: ctx.pipeline.id,
      name: "r",
      expected_updated_at: DateTime.to_iso8601(ctx.pipeline.updated_at)
    }

    assert {:error, error} = run(args, ctx.tenant, ctx.actor)
    message = Exception.message(error)
    assert message =~ "stale"
    assert message =~ DateTime.to_iso8601(current)
    assert message =~ "by "
  end

  test "an unparsable value is a tool error", ctx do
    args = %{pipeline_id: ctx.pipeline.id, name: "r", expected_updated_at: "yesterday"}
    assert {:error, error} = run(args, ctx.tenant, ctx.actor)
    assert Exception.message(error) =~ "ISO 8601"
  end

  test "without it the update goes through", ctx do
    assert {:ok, %{name: "q"}} =
             run(%{pipeline_id: ctx.pipeline.id, name: "q"}, ctx.tenant, ctx.actor)
  end
end
