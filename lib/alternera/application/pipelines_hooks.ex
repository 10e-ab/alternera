defmodule Alternera.Application.PipelinesHooks do
  @moduledoc """
  The implementation of `Alternera.Pipelines.Hooks`: what `Testing`,
  `ExportImport` and `Assistant` answer for `Pipelines`. It sits in the composition root because
  `Pipelines` may not name either.
  """

  @behaviour Alternera.Pipelines.Hooks

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.ReleaseDirectory
  alias Alternera.Testing.VariableSubstitutor

  @impl true
  defdelegate load_variables_with_secrets(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  defdelegate fetch_variables_with_secrets(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  defdelegate variable_names(tenant_id, environment_id), to: VariableSubstitutor

  @impl true
  defdelegate variable_names_everywhere(tenant_id), to: VariableSubstitutor

  @impl true
  def invalidate_variable_cache(tenant_id), do: VariableSubstitutor.invalidate_cache(tenant_id)

  @impl true
  defdelegate freeze_pipeline_tests(pipeline_ids, tenant_id),
    to: Alternera.Testing.PipelineTests,
    as: :freeze

  @impl true
  defdelegate schema_test_uses(tenant_id),
    to: Alternera.Testing.AssertionSchemas,
    as: :test_uses

  @impl true
  def export_release_yaml(release, scope, include_files?) do
    with {:ok, exported, left_out} <- exported(release, scope, include_files?) do
      {:ok, %{yaml: Exporter.to_yaml(exported), files_left_out: left_out}}
    end
  end

  @impl true
  def export_release_files(release, scope, include_files?) do
    with {:ok, exported, left_out} <- exported(release, scope, include_files?) do
      {:ok, %{files: ReleaseDirectory.files(exported), files_left_out: left_out}}
    end
  end

  @impl true
  def git_release_files(release, scope, source, frozen_tests) do
    with {:ok, exported} <- Exporter.export_release(release, scope) do
      exported =
        if frozen_tests == :left_out,
          do:
            Map.update(exported, "pipelines", [], fn ps ->
              Enum.map(ps, &Map.delete(&1, "tests"))
            end),
          else: exported

      {:ok, ReleaseDirectory.files(exported, source)}
    end
  end

  defp exported(release, scope, include_files?) do
    with {:ok, exported} <- Exporter.export_release(release, scope) do
      if include_files?,
        do: {:ok, exported, []},
        else:
          {:ok, Map.delete(exported, "files"), Enum.map(exported["files"] || [], & &1["digest"])}
    end
  end

  @impl true
  def disabled_recipes(tenant_id), do: ContextOverrides.disabled_names(tenant_id, "recipe:")
end
