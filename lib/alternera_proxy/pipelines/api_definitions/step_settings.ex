defmodule AlterneraProxy.Pipelines.ApiDefinitions.StepSettings do
  @moduledoc """
  A step field that names an API definition (`api_definition: true` in its
  plugin's `settings_schema/0`, `AlterneraProxy.Plugin.schema_field`), as
  the proxy serves it:

    * `resolve_settings/4`, when a pipeline is prepared
      (`Runner.Prepare`): the name is replaced with the definition as the
      step checks against it (`ApiDefinitions.Compile`), the revision the
      traffic reads: the stored one for preview traffic, pipeline tests and
      live traffic without release control, the active release's pin
      (`ApiDefinitions.pinned/1`) for live traffic under release control.
      Its registry schemas come from the same lookup the step's own schema
      fields use (`SchemaRegistry`). A definition saved drops the tenant's
      prepared pipelines (`ApiDefinitions.saved/1`), so the next request
      reads it again;
    * `step_errors/3`, a pipeline's save check: the field holds a name, and
      a definition of that name exists. An import skips the second half:
      its definitions are written before its pipelines, and a preview has
      none of them stored yet. A name that is gone when the pipeline is
      prepared fails the step's preparation instead;
    * `used_by/2`, the stored steps that name a definition, which a delete
      or a rename of it is refused while there are any;
    * `editor_list/1`, what the step editors pick from (`api_definitions`,
      `AlterneraProxy.Plugin.Editor`).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.SystemActor

  @doc "The keys of `module`'s settings that name an API definition."
  @spec fields(module()) :: [String.t()]
  def fields(module) do
    if function_exported?(module, :settings_schema, 0) do
      for %{key: key, api_definition: true} <- module.settings_schema(), do: key
    else
      []
    end
  end

  @doc "Whether the plugin `id` has a setting that names an API definition."
  @spec names_definition?(term()) :: boolean()
  def names_definition?(id) do
    case PluginRegistry.fetch(id) do
      {:ok, module} -> fields(module) != []
      :error -> false
    end
  end

  @doc """
  `settings` with each field that names a definition replaced by the
  definition compiled (see the moduledoc), for `tenant_id`'s `source`
  traffic (`:newest` or `:live`), its registry schemas from `lookup`.
  `{:ok, settings}` or `{:error, [message]}` (logged).
  """
  @spec resolve_settings(module(), map(), map(), Closure.lookup()) ::
          {:ok, map()} | {:error, [String.t()]}
  def resolve_settings(module, settings, identity, lookup) when is_map(settings) do
    module
    |> fields()
    |> Enum.reduce_while({:ok, settings}, fn key, {:ok, acc} ->
      case Map.get(acc, key) do
        name when is_binary(name) ->
          case resolve(name, identity, lookup) do
            {:ok, compiled} ->
              {:cont, {:ok, Map.put(acc, key, compiled)}}

            {:error, reason} ->
              Logger.warning(
                "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}): " <>
                  "#{key} #{inspect(name)}: #{reason}"
              )

              {:halt, {:error, ["#{key}: #{reason}"]}}
          end

        # Not a name: left for the plugin to refuse.
        _other ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  def resolve_settings(_module, settings, _identity, _lookup), do: {:ok, settings}

  defp resolve(name, identity, lookup) do
    tenant_id = Map.get(identity, :tenant_id)
    source = Map.get(identity, :schemas, :live)

    with {:ok, definition} <- by_name(tenant_id, name),
         {:ok, revision} <- revision(definition, source) do
      Compile.compile(Map.put(revision, :name, name), lookup)
    end
  end

  defp by_name(nil, name), do: {:error, "no tenant to read API definition #{name} from"}

  defp by_name(tenant_id, name) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id and name == ^name)
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, %ApiDefinition{} = definition} ->
        {:ok, definition}

      {:ok, nil} ->
        {:error, "there is no API definition named #{name}"}

      {:error, error} ->
        Logger.error(
          "Failed to read API definition #{inspect(name)} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, "API definition #{name} could not be read"}
    end
  end

  defp revision(definition, :newest), do: {:ok, stored(definition)}

  defp revision(definition, :live) do
    case ApiDefinitions.pinned(definition.tenant_id) do
      {:ok, nil} ->
        {:ok, stored(definition)}

      {:ok, pins} ->
        case Map.fetch(pins, definition.id) do
          {:ok, revision} -> snapshot(definition, revision)
          :error -> {:error, "API definition #{definition.name} is not in the active release"}
        end

      # Logged by `pinned/1`.
      :error ->
        {:error, "the active release could not be read"}
    end
  end

  defp stored(definition),
    do: %{
      revision: definition.revision,
      base_path: definition.base_path,
      document: definition.document
    }

  defp snapshot(definition, revision) do
    case ApiDefinitions.revision_snapshot(definition.tenant_id, definition.id, revision) do
      {:ok, snapshot} ->
        {:ok,
         %{revision: revision, base_path: snapshot["base_path"], document: snapshot["document"]}}

      # Logged by `revision_snapshot/3`.
      :error ->
        {:error, "revision #{revision} of API definition #{definition.name} could not be read"}
    end
  end

  @doc """
  The save check of a pipeline's steps that name an API definition (see
  the moduledoc): `[{section, message}]`, empty when all do.
  """
  @spec step_errors(map(), String.t() | nil, boolean()) :: [{atom(), String.t()}]
  def step_errors(lists, tenant_id, import?) do
    steps = named(lists)

    if steps == [] do
      []
    else
      names = if import? or is_nil(tenant_id), do: :any, else: names(tenant_id)

      for {entry, key, value} <- steps,
          message <- field_error(key, value, names),
          do: {entry.section, "step #{entry.label}: #{message}"}
    end
  end

  # `{entry, key, value}` for each field of `lists`' steps that names a
  # definition (`Refs.Walk.nodes/1` entries).
  defp named(lists) do
    for %{node: node} = entry <- Walk.nodes(lists),
        Node.type(node) == :step,
        {:ok, module} <- [PluginRegistry.fetch(Walk.field(node, "plugin"))],
        (keys = fields(module)) != [],
        settings = Walk.fetch_settings(node),
        is_map(settings),
        key <- keys,
        do: {entry, key, Map.get(settings, key)}
  end

  @doc """
  The steps of `tenant_id`'s stored pipelines that name the definition
  `name`, as `"<pipeline> (step <step>)"`: `{:ok, uses}` or `:error`
  (logged). A delete or a rename of the definition is refused while there
  are any (`ApiDefinitions.NotInUse`).
  """
  @spec used_by(String.t(), String.t()) :: {:ok, [String.t()]} | :error
  def used_by(tenant_id, name) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name | Flow.keys()])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        uses =
          for pipeline <- Enum.sort_by(pipelines, & &1.name),
              {entry, _key, ^name} <- named(Flow.sections(pipeline)),
              uniq: true,
              do: "#{pipeline.name} (step #{entry.label})"

        {:ok, uses}

      {:error, error} ->
        Logger.error(
          "Failed to read the pipelines of tenant #{tenant_id} for API definition " <>
            "#{inspect(name)}'s uses: #{inspect(error)}"
        )

        :error
    end
  end

  defp field_error(key, name, names) when is_binary(name) and name != "" do
    cond do
      names == :any -> []
      MapSet.member?(names, name) -> []
      true -> ["#{key}: there is no API definition named #{name}"]
    end
  end

  defp field_error(key, _value, _names), do: ["#{key}: name an API definition"]

  # A failed read is logged and checks nothing: the preparation still
  # refuses a name that is not there.
  defp names(tenant_id) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, definitions} ->
        MapSet.new(definitions, & &1.name)

      {:error, error} ->
        Logger.error(
          "Failed to read the API definition names of tenant #{tenant_id}: #{inspect(error)}"
        )

        :any
    end
  end

  @doc """
  The tenant's definitions as the step editors list them: `%{name,
  base_path, operations}`, `operations` as `"GET /orders/{id}"`, sorted
  by name. `[]` when they cannot be read (logged).
  """
  @spec editor_list(String.t() | nil) :: [map()]
  def editor_list(nil), do: []

  def editor_list(tenant_id) do
    case list(tenant_id) do
      {:ok, definitions} ->
        definitions
        |> Enum.sort_by(& &1.name)
        |> Enum.map(fn definition ->
          %{
            name: definition.name,
            base_path: definition.base_path,
            operations: Enum.map(Operations.list(definition.document), & &1.key)
          }
        end)

      :error ->
        []
    end
  end

  defp list(tenant_id) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, definitions} ->
        {:ok, definitions}

      {:error, error} ->
        Logger.error(
          "Failed to list the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end
end
