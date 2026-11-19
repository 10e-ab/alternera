defmodule AlterneraProxy.Pipelines.SchemaRegistry.UsedBy do
  @moduledoc """
  What refers to a registry schema: the steps of the tenant's stored
  pipelines whose schema fields (`SchemaRegistry.schema_fields/1`) name it,
  the `json` parameters they declare with it as their schema
  (`Declarations.schema_of/1`), the other stored schemas whose bodies
  do, and the API definitions whose documents do (`ApiDefinition`). A
  delete is refused while
  the list is not empty (`SchemaRegistry.Validate.NotInUse`); the Schemas
  tab shows it.

  A reference with a version (`registry:orders/Order@^1.4`) counts as a
  use of the name: it is shown with the others.

  Stored rows only. A revision a release pinned keeps working after the
  schema is deleted: live traffic reads it from the schema's versions
  (`SchemaRegistry.revision_body/3`).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Hooks
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.SystemActor

  @type use ::
          %{kind: :step, pipeline_id: String.t(), pipeline_name: String.t(), step: String.t()}
          | %{
              kind: :parameter,
              pipeline_id: String.t(),
              pipeline_name: String.t(),
              parameter: String.t()
            }
          | %{kind: :schema, name: String.t()}
          | %{kind: :definition, definition_id: String.t(), definition_name: String.t()}
          | %{kind: :test, test_id: String.t(), test_name: String.t()}
          | %{
              kind: :pipeline_test,
              test_id: String.t(),
              test_name: String.t(),
              pipeline_id: String.t(),
              pipeline_name: String.t() | nil
            }

  @doc """
  Every use of each name in `tenant_id`, `%{name => [use]}`: `{:ok, uses}`
  or `{:error, error}` (logged).
  """
  @spec all(String.t()) :: {:ok, %{String.t() => [use()]}} | {:error, term()}
  def all(tenant_id) do
    with {:ok, pipelines} <- pipelines(tenant_id),
         {:ok, schemas} <- schemas(tenant_id),
         {:ok, definitions} <- definitions(tenant_id),
         {:ok, test_uses} <- Hooks.schema_test_uses(tenant_id) do
      step_uses =
        for pipeline <- pipelines,
            {name, step} <- pipeline_references(pipeline),
            do:
              {name,
               %{kind: :step, pipeline_id: pipeline.id, pipeline_name: pipeline.name, step: step}}

      parameter_uses =
        for pipeline <- pipelines,
            {name, parameter} <- parameter_references(pipeline),
            do:
              {name,
               %{
                 kind: :parameter,
                 pipeline_id: pipeline.id,
                 pipeline_name: pipeline.name,
                 parameter: parameter
               }}

      schema_uses =
        for schema <- schemas,
            name <- Closure.references(schema.body),
            name != schema.name,
            do: {name, %{kind: :schema, name: schema.name}}

      definition_uses =
        for definition <- definitions,
            name <- ApiDefinitions.document_references(definition.document),
            do:
              {name,
               %{
                 kind: :definition,
                 definition_id: definition.id,
                 definition_name: definition.name
               }}

      pipeline_names = Map.new(pipelines, &{&1.id, &1.name})

      test_uses =
        Enum.map(test_uses, fn
          {name, %{kind: :pipeline_test, pipeline_id: id} = use} ->
            {name, Map.put(use, :pipeline_name, Map.get(pipeline_names, id))}

          other ->
            other
        end)

      uses = step_uses ++ parameter_uses ++ schema_uses ++ definition_uses ++ test_uses
      {:ok, Enum.group_by(uses, &elem(&1, 0), &elem(&1, 1))}
    end
  end

  @doc "The uses of `name`: `{:ok, uses}` or `{:error, error}` (logged)."
  @spec of(String.t(), String.t()) :: {:ok, [use()]} | {:error, term()}
  def of(tenant_id, name) do
    with {:ok, uses} <- all(tenant_id), do: {:ok, Map.get(uses, name, [])}
  end

  @doc """
  `{name, step}` for each registry name the steps of `pipeline` (its
  stored sections) refer to, `step` its id or label.
  """
  @spec pipeline_references(map()) :: [{String.t(), String.t()}]
  def pipeline_references(pipeline) do
    pipeline
    |> Flow.sections()
    |> schema_steps()
    |> Enum.flat_map(fn {entry, module, settings} ->
      for name <- SchemaRegistry.settings_references(module, settings),
          do: {Closure.base_name(name), entry.label}
    end)
    |> Enum.uniq()
  end

  @doc """
  `{name, parameter}` for each registry name the parameters `pipeline`
  declares refer to.
  """
  @spec parameter_references(map()) :: [{String.t(), String.t()}]
  def parameter_references(pipeline) do
    for parameter <- List.wrap(Map.get(pipeline, :parameters)),
        is_map(parameter),
        schema = Declarations.schema_of(parameter),
        schema != nil,
        name <- Closure.references(schema),
        uniq: true,
        do: {Closure.base_name(name), parameter["name"]}
  end

  @doc """
  `{entry, plugin, settings}` for each step of `lists` (a pipeline's
  sections) whose settings refer to the registry (`Refs.Walk.nodes/2`
  entries).
  """
  @spec schema_steps(map()) :: [{Walk.entry(), module(), map()}]
  def schema_steps(lists) do
    for %{node: node} = entry <- Walk.nodes(lists),
        Node.type(node) == :step,
        {:ok, module} <- [PluginRegistry.fetch(Walk.field(node, "plugin"))],
        settings = Walk.fetch_settings(node),
        is_map(settings),
        SchemaRegistry.settings_references(module, settings) != [],
        do: {entry, module, settings}
  end

  defp pipelines(tenant_id) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name, :parameters | Flow.keys()])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> logged("pipelines", tenant_id)
  end

  defp schemas(tenant_id) do
    tenant_id
    |> Schema.list_for_tenant(actor: SystemActor.new(), tenant: tenant_id)
    |> logged("schemas", tenant_id)
  end

  defp definitions(tenant_id) do
    tenant_id
    |> ApiDefinition.list_for_tenant(actor: SystemActor.new(), tenant: tenant_id)
    |> logged("API definitions", tenant_id)
  end

  defp logged({:ok, rows}, _what, _tenant_id), do: {:ok, rows}

  defp logged({:error, error}, what, tenant_id) do
    Logger.error(
      "Could not read the #{what} of tenant #{tenant_id} for schema uses: " <>
        inspect(error)
    )

    {:error, error}
  end
end
