defmodule AlterneraProxy.Application.PipelinesHooks do
  @moduledoc """
  The implementation of `AlterneraProxy.Pipelines.Hooks`: what `Testing`
  answers for `Pipelines`. It sits in the composition root because `Pipelines`
  may not name `Testing`.
  """

  @behaviour AlterneraProxy.Pipelines.Hooks

  alias AlterneraProxy.Testing.VariableSubstitutor

  @impl true
  defdelegate load_variables_with_secrets(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  def invalidate_variable_cache(tenant_id), do: VariableSubstitutor.invalidate_cache(tenant_id)

  @impl true
  defdelegate freeze_pipeline_tests(pipeline_ids, tenant_id),
    to: AlterneraProxy.Testing.PipelineTests,
    as: :freeze
end
