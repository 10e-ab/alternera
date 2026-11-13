defmodule AlterneraProxy.Mcp.PipelinesToolsStepDefaultsTest do
  @moduledoc """
  `create_pipeline` and `update_pipeline` write a pipeline without its
  editing session: a step they add takes the pipeline's step defaults
  (`Plugins.Configuration.StepDefaults`), a step the pipeline held keeps
  its own.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {:ok, tenant: tenant, actor: actor}
  end

  defp run(action, args, ctx) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  @config %{
    "id" => "config",
    "plugin" => "configuration",
    "settings" => %{
      "plugins" => %{
        "fail" => %{"step_defaults" => %{"on_error" => "continue", "timeout_ms" => 3000}}
      }
    }
  }

  test "a step added by create_pipeline or update_pipeline takes the defaults", ctx do
    {:ok, created} =
      run(
        :create_pipeline,
        %{
          name: "defaults",
          host_pattern: "defaults-#{ctx.tenant.id}.example.com",
          priority: 50,
          before: [@config, %{"id" => "first", "plugin" => "fail", "settings" => %{}}]
        },
        ctx
      )

    stored = Ash.get!(Pipeline, created.id, authorize?: false, tenant: ctx.tenant.id)
    assert [_config, %{"on_error" => "continue", "timeout_ms" => 3000}] = stored.before

    first = %{"id" => "first", "plugin" => "fail", "settings" => %{}, "timeout_ms" => 10}

    {:ok, _updated} =
      run(
        :update_pipeline,
        %{
          pipeline_id: created.id,
          before: [@config, first, %{"id" => "second", "plugin" => "fail", "settings" => %{}}]
        },
        ctx
      )

    stored = Ash.get!(Pipeline, created.id, authorize?: false, tenant: ctx.tenant.id)
    assert [_config, kept, added] = stored.before
    assert kept["timeout_ms"] == 10
    refute Map.has_key?(kept, "on_error")
    assert %{"on_error" => "continue", "timeout_ms" => 3000} = added
  end
end
