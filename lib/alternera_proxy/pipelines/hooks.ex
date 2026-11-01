defmodule AlterneraProxy.Pipelines.Hooks do
  @moduledoc """
  What `Pipelines` asks of `Testing` and `ExportImport`, which sit above it: the
  contract, and the calls that go to it.

  Tenant variables are `Testing` resources, and pipeline steps resolve them
  from `Testing.VariableSubstitutor`'s per-node cache. `Testing` depends on
  `Pipelines`, so this module does not reference it. Each call goes to the
  implementation `config/config.exs` names under `:pipelines_hooks`
  (`AlterneraProxy.Application.PipelinesHooks`), looked up when the hook runs.

  What a hook raises reaches its caller.
  """

  @doc "`Testing.VariableSubstitutor.load_variables_with_secrets/2`."
  @callback load_variables_with_secrets(
              tenant_id :: String.t() | nil,
              environment_id :: String.t() | nil
            ) :: {map(), [String.t()]}

  @doc "`Testing.VariableSubstitutor.invalidate_cache/1`."
  @callback invalidate_variable_cache(tenant_id :: String.t() | nil) :: term()

  @doc "See `c:load_variables_with_secrets/2`."
  def load_variables_with_secrets(tenant_id, environment_id),
    do: impl().load_variables_with_secrets(tenant_id, environment_id)

  @doc "`Testing.PipelineTests.freeze/2`: the tests a release keeps of its pipelines."
  @callback freeze_pipeline_tests(pipeline_ids :: [String.t()], tenant_id :: String.t()) ::
              {:ok, %{String.t() => [map()]}} | {:error, term()}

  @doc "`ExportImport.Exporter.export_release/2` as YAML: a release's file."
  @callback export_release_yaml(release :: map(), scope :: term()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "See `c:invalidate_variable_cache/1`."
  def invalidate_variable_cache(tenant_id), do: impl().invalidate_variable_cache(tenant_id)

  @doc "See `c:freeze_pipeline_tests/2`."
  def freeze_pipeline_tests(pipeline_ids, tenant_id),
    do: impl().freeze_pipeline_tests(pipeline_ids, tenant_id)

  @doc "See `c:export_release_yaml/2`."
  def export_release_yaml(release, scope), do: impl().export_release_yaml(release, scope)

  defp impl, do: Application.fetch_env!(:alternera_proxy, :pipelines_hooks)
end
