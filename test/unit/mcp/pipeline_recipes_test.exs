defmodule AlterneraProxy.Mcp.PipelineRecipesTest do
  @moduledoc """
  The guide's recipes (`PipelineGuide.recipes/0`, topic `recipes`) are
  what a small model copies, so each must be a pipeline the save check
  takes whose test passes on it: each pair of YAML blocks (the pipeline,
  then its tests) goes through `check_pipeline_text` as a new pipeline.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.TestHelpers

  defp recipes do
    ~r/^##### (.+?)\n.*?```yaml\n(.*?)```.*?```yaml\n(.*?)```/ms
    |> Regex.scan(PipelineGuide.recipes(), capture: :all_but_first)
  end

  setup do
    tenant = TestHelpers.create_tenant()
    # The settings a running proxy holds for the tenant: body steps run.
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  test "get_pipeline_guide serves the recipes and the core names them first" do
    assert {:ok, recipes} = PipelineGuide.guide("recipes")
    assert recipes == PipelineGuide.recipes()

    {:ok, core} = PipelineGuide.guide(nil)
    assert core =~ "First read topic recipes"
    assert core =~ "- recipes: whole pipelines with their tests"
    assert length(recipes()) == 4
  end

  test "each recipe passes the save check and its test passes on it", ctx do
    for [title, pipeline, tests] <- recipes() do
      result =
        PipelinesTools
        |> Ash.ActionInput.for_action(:check_pipeline_text, %{text: pipeline, tests: tests},
          actor: ctx.actor,
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()

      assert {:ok, %{valid: true, tests_passed: true}} = result, "#{title}: #{inspect(result)}"
    end
  end
end
