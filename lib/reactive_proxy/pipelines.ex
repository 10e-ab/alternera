defmodule ReactiveProxy.Pipelines do
  @moduledoc """
  The Pipelines domain handles request routing and transformation rules.

  Holds the rule resource, its executions and the compiled-rule resources.
  Evaluation lives in `ReactiveProxy.Pipelines.Engine` and
  `ReactiveProxy.Pipelines.Evaluator`. The code interfaces
  (`Pipeline.get_pipeline/2`, `CompiledModule.get_latest_module/2`, …) are
  defined on the resources, not here: code the resources reach calls them,
  and a call into this module from there made it part of a compile-time
  dependency cycle.
  """

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain, AshPaperTrail.Domain]

  admin do
    show? true
  end

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource ReactiveProxy.Pipelines.Pipeline
    resource ReactiveProxy.Pipelines.PipelineExecution
    resource ReactiveProxy.Pipelines.CompilationStatus
    resource ReactiveProxy.Pipelines.StoreConfig
    resource ReactiveProxy.Pipelines.CompiledModule
  end

  authorization do
    authorize :by_default
  end

  alias ReactiveProxy.Pipelines.Cache

  @doc """
  Starts the ETS cache for pipelines.
  """
  def start_cache, do: Cache.start()

  @doc """
  Clears the pipelines cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all), do: Cache.clear(tenant_id)
end
