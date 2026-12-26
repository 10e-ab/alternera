defmodule Alternera.Pipelines.SchemaRegistry.UsedBy do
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

  A request's draft of a pipeline (`Pipelines.RequestDraft`) counts for what
  it names and its pipeline does not, under the pipeline's name marked as a
  draft.

  Stored rows only. A revision a release pinned keeps working after the
  schema is deleted: live traffic reads it from the schema's versions
  (`SchemaRegistry.revision_body/3`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Refs.Walk
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.SystemActor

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
         {:ok, drafts} <- drafts(tenant_id, pipelines),
         {:ok, schemas} <- schemas(tenant_id),
         {:ok, definitions} <- definitions(tenant_id),
         {:ok, test_uses} <- Hooks.schema_test_uses(tenant_id) do
      pipeline_uses = Enum.flat_map(pipelines, &uses_of/1) ++ draft_uses(drafts)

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

      uses = pipeline_uses ++ schema_uses ++ definition_uses ++ test_uses
      {:ok, Enum.group_by(uses, &elem(&1, 0), &elem(&1, 1))}
    end
  end

  defp uses_of(pipeline) do
    of = %{pipeline_id: pipeline.id, pipeline_name: pipeline.name}

    steps =
      for {name, step} <- pipeline_references(pipeline),
          do: {name, Map.merge(of, %{kind: :step, step: step})}

    parameters =
      for {name, parameter} <- parameter_references(pipeline),
          do: {name, Map.merge(of, %{kind: :parameter, parameter: parameter})}

    steps ++ parameters
  end

  # What a draft names that its pipeline, as saved, does not.
  defp draft_uses(drafts) do
    for {pipeline, draft} <- drafts,
        use <- uses_of(%{draft | name: pipeline.name}) -- uses_of(pipeline),
        uniq: true do
      {name, use} = use
      {name, %{use | pipeline_name: "#{pipeline.name} (a request's draft)"}}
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

  # `{the pipeline, the pipeline as the draft has it}` for each draft.
  defp drafts(tenant_id, pipelines) do
    by_id = Map.new(pipelines, &{&1.id, &1})

    with {:ok, drafts} <-
           RequestDraft
           |> Ash.Query.filter(tenant_id == ^tenant_id)
           |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
           |> logged("requests' drafts", tenant_id) do
      {:ok,
       for(
         draft <- drafts,
         pipeline = by_id[draft.pipeline_id],
         do: {pipeline, RequestDraft.pipeline(draft, pipeline)}
       )}
    end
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
