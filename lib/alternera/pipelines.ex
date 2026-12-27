defmodule Alternera.Pipelines do
  @moduledoc """
  The Pipelines domain handles request routing and transformation rules.

  Holds the rule resource, its executions and the compiled-rule resources.
  Evaluation lives in `Alternera.Pipelines.Engine` and
  `Alternera.Pipelines.Evaluator`. The code interfaces
  (`Pipeline.get_pipeline/2`, `CompiledModule.get_latest_module/2`, …) are
  defined on the resources, not here: code the resources reach calls them,
  and a call into this module from there made it part of a compile-time
  dependency cycle.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      Alternera.Proxy,
      Alternera.Proxy.Streaming.H1Grammar,
      Alternera.Testing.Assertions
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
    resource Alternera.Pipelines.Pipeline
    resource Alternera.Pipelines.RequestDraft
    resource Alternera.Pipelines.DraftToken
    resource Alternera.Pipelines.MigrationUnit
    resource Alternera.Pipelines.MigrationSite
    resource Alternera.Pipelines.PipelineExecution
    resource Alternera.Pipelines.PipelineRelease
    resource Alternera.Pipelines.PipelineReleaseActivation
    resource Alternera.Pipelines.EnvironmentGitRead
    resource Alternera.Pipelines.PluginFile
    resource Alternera.Pipelines.PluginSwitch
    resource Alternera.Pipelines.CompilationStatus
    resource Alternera.Pipelines.StoreConfig
    resource Alternera.Pipelines.StoreEntry
    resource Alternera.Pipelines.CompiledModule
    resource Alternera.Pipelines.Convention
    resource Alternera.Pipelines.Recipe
    resource Alternera.Pipelines.Trigger
    resource Alternera.Pipelines.Schema
    resource Alternera.Pipelines.ApiDefinition
    resource Alternera.Pipelines.ApiDefinitionRelease
    resource Alternera.Pipelines.ApiExample
    resource Alternera.Pipelines.TriggerState
    resource Alternera.Pipelines.GitConnection
  end

  authorization do
    authorize :by_default
  end

  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange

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
