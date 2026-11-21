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

  use Boundary,
    top_level?: true,
    deps: [
      AlterneraProxy,
      AlterneraProxy.Proxy,
      AlterneraProxy.Proxy.Streaming.H1Grammar,
      AlterneraProxy.Testing.Assertions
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
    resource AlterneraProxy.Pipelines.PipelineRelease
    resource AlterneraProxy.Pipelines.PluginFile
    resource AlterneraProxy.Pipelines.CompilationStatus
    resource AlterneraProxy.Pipelines.StoreConfig
    resource AlterneraProxy.Pipelines.StoreEntry
    resource AlterneraProxy.Pipelines.CompiledModule
    resource AlterneraProxy.Pipelines.Convention
    resource AlterneraProxy.Pipelines.Recipe
    resource AlterneraProxy.Pipelines.Trigger
    resource AlterneraProxy.Pipelines.Schema
    resource AlterneraProxy.Pipelines.ApiDefinition
    resource AlterneraProxy.Pipelines.ApiDefinitionRelease
    resource AlterneraProxy.Pipelines.ApiExample
    resource AlterneraProxy.Pipelines.TriggerState
  end

  authorization do
    authorize :by_default
  end

  alias AlterneraProxy.Pipelines.Cache
  alias AlterneraProxy.Pipelines.Changes.ClearCacheAfterChange

  @doc """
  Starts the ETS cache for pipelines.
  """
  def start_cache, do: Cache.start()

  @doc """
  Clears the pipelines cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all), do: Cache.clear(tenant_id)

  @doc """
  The context a pipeline write made inside a surrounding transaction sets,
  so its caches are cleared and its change announced only after that
  transaction commits, by `announce_committed/3`
  (`Changes.ClearCacheAfterChange`).
  """
  @spec in_transaction_context() :: map()
  def in_transaction_context, do: %{announce: :after_commit, warn_on_transaction_hooks?: false}

  @doc """
  Clears the caches and announces a pipeline write made with
  `in_transaction_context/0`, once its transaction committed.
  """
  @spec announce_committed(Ash.Changeset.t(), struct(), term()) :: :ok
  def announce_committed(changeset, record, actor),
    do: ClearCacheAfterChange.committed(changeset, record, actor)
end
