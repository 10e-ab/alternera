defmodule AlterneraProxy.Pipelines do
  @moduledoc """
  The Pipelines domain handles request routing and transformation rules.

  Holds the rule resource, its executions and the compiled-rule resources.
  Evaluation lives in `AlterneraProxy.Pipelines.Engine` and
  `AlterneraProxy.Pipelines.Evaluator`. The code interfaces
  (`Pipeline.get_pipeline/2`, `CompiledModule.get_latest_module/2`, …) are
  defined on the resources, not here: code the resources reach calls them,
  and a call into this module from there made it part of a compile-time
  dependency cycle.
  """

  use AlterneraProxy.DomainBoundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.Proxy],
    dirty_xrefs: [
      AlterneraProxy.ExportImport.Exporter,
      AlterneraProxy.Plugins,
      AlterneraProxy.Plugins.ForEach,
      AlterneraProxy.Plugins.Script,
      AlterneraProxy.Plugins.Script.Reads,
      AlterneraProxy.Plugins.Script.Sandbox,
      AlterneraProxy.Testing.Assertions.Evaluator,
      AlterneraProxy.Testing.Assertions.IgnoreFields,
      AlterneraProxy.Testing.Assertions.StepSpyAssertion,
      AlterneraProxy.Testing.BodyMatch,
      AlterneraProxy.Testing.ExchangeSnapshot,
      AlterneraProxy.Testing.VariableSubstitutor
    ],
    exports: :all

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
    resource AlterneraProxy.Pipelines.Pipeline
    resource AlterneraProxy.Pipelines.PipelineExecution
    resource AlterneraProxy.Pipelines.CompilationStatus
    resource AlterneraProxy.Pipelines.StoreConfig
    resource AlterneraProxy.Pipelines.CompiledModule
  end

  authorization do
    authorize :by_default
  end

  alias AlterneraProxy.Pipelines.Cache

  @doc """
  Starts the ETS cache for pipelines.
  """
  def start_cache, do: Cache.start()

  @doc """
  Clears the pipelines cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all), do: Cache.clear(tenant_id)
end
