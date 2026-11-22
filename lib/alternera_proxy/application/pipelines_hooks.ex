defmodule AlterneraProxy.Application.PipelinesHooks do
  @moduledoc """
  The implementation of `AlterneraProxy.Pipelines.Hooks`: what `Testing`,
  `ExportImport` and `Assistant` answer for `Pipelines`. It sits in the composition root because
  `Pipelines` may not name either.
  """

  @behaviour AlterneraProxy.Pipelines.Hooks

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Testing.VariableSubstitutor

  @impl true
  defdelegate load_variables_with_secrets(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  defdelegate fetch_variables_with_secrets(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  defdelegate variable_names(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  def invalidate_variable_cache(tenant_id), do: VariableSubstitutor.invalidate_cache(tenant_id)

  @impl true
  defdelegate freeze_pipeline_tests(pipeline_ids, tenant_id),
    to: AlterneraProxy.Testing.PipelineTests,
    as: :freeze

  @impl true
  defdelegate schema_test_uses(tenant_id),
    to: AlterneraProxy.Testing.AssertionSchemas,
    as: :test_uses

  @impl true
  def export_release_yaml(release, scope, include_files?) do
    with {:ok, exported} <- Exporter.export_release(release, scope) do
      {exported, left_out} =
        if include_files?,
          do: {exported, []},
          else: {Map.delete(exported, "files"), Enum.map(exported["files"] || [], & &1["digest"])}

      {:ok, %{yaml: Exporter.to_yaml(exported), files_left_out: left_out}}
    end
  end

  @impl true
  def disabled_recipes(tenant_id), do: ContextOverrides.disabled_names(tenant_id, "recipe:")
end
