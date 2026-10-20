defmodule ReactiveProxy.Pipelines do
  @moduledoc """
  The Pipelines domain handles request routing and transformation rules.

  Holds the rule resource, its executions and the compiled-rule resources.
  Evaluation lives in `ReactiveProxy.Pipelines.Engine` and
  `ReactiveProxy.Pipelines.Evaluator`.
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
    resource ReactiveProxy.Pipelines.Pipeline do
      define :update_pipeline, action: :update
      define :delete_pipeline, action: :destroy
      define :get_pipeline, action: :read, get_by: [:id]
      define :list_enabled_pipelines_by_tenant, action: :enabled_by_tenant, args: [:tenant_id]
    end

    resource ReactiveProxy.Pipelines.PipelineExecution do
      define :get_execution, action: :read, get_by: [:id]
    end

    resource ReactiveProxy.Pipelines.CompilationStatus do
      define :get_compilation_status_by_tenant, action: :by_tenant, args: [:tenant_id]
      define :create_compilation_status, action: :create
      define :update_compilation_status, action: :update
    end

    resource ReactiveProxy.Pipelines.StoreConfig

    resource ReactiveProxy.Pipelines.CompiledModule do
      define :create_compiled_module, action: :create
      define :get_module_by_version, action: :by_tenant_and_version, args: [:tenant_id, :version]
      define :get_latest_module, action: :latest_by_tenant, args: [:tenant_id]
      define :delete_compiled_module, action: :destroy
    end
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
