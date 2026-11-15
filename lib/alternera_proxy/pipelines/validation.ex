defmodule AlterneraProxy.Pipelines.Validation do
  @moduledoc """
  Checks a pipeline as a save would, without saving: the MCP tool
  `validate_pipeline`, the JSON:API route
  `POST /tenants/:tenant_id/pipelines/validate` and the editor's save
  errors share it.

  `validate/2` builds the changeset the `:create` action (or, given a
  stored pipeline, the `:update` action) would build, so every change
  that checks a write runs exactly as on save: the match conditions
  (`Changes.ValidateConditions`), the sections and On error with every node,
  plugin setting, container, id and the pivot's place
  (`Changes.ValidateSections`, through `Pipelines.FlowCheck`), the called
  pipelines' existence, the linked
  exchange. The changeset is never submitted, so nothing is written and no
  policy is asked. What only the database decides (a name another
  pipeline of the tenant already has) is not checked.

  Errors are keyed: `field` (the input it is about), and for an error in
  a section or On error the `section` (`before`, `implementation`,
  `after` or `on_error`) and the `node` (the node's id, or its path such
  as `after/2` when it has none) with the
  message's own text. `locate/1` reads such a message in the form
  `FlowCheck` writes it, `"<list> step <id or path>: <text>"`. Warnings
  are what an accepted write is accepted with (an Implementation of own
  steps that cannot produce a response).
  """

  require Logger

  alias AlterneraProxy.Pipelines.Changes.ValidateSections
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Runner

  @type error :: %{
          field: String.t() | nil,
          section: String.t() | nil,
          node: String.t() | nil,
          message: String.t()
        }

  @type result :: %{
          valid: boolean(),
          errors: [error()],
          warnings: [String.t()],
          before: [map()],
          implementation: [map()],
          after: [map()],
          on_error: [map()],
          streaming: %{request: term(), response: term()} | nil
        }

  @locate ~r/\A(before|implementation|after|on_error) step (\S+?)(?::\s|\s)(.*)\z/s

  @doc """
  Checks `attrs` (atom or string keys, the inputs of the create or update
  action) as a save would.

  Options:

    * `:tenant_id` — the pipeline's tenant (required);
    * `:pipeline` — the stored pipeline; the check is then the update's:
      only the given fields change, and a stored step left as it was is
      exempt as on save;
    * `:actor` — passed to the changeset (no policy is checked);
    * `:context` — set on the changeset (`ValidateSections.pending_key/0`);
    * `:plugin_checks` — false leaves out the checks plugins make outside
      the proxy (`Pipelines.PluginSaveWarnings`, a plugin host's round
      trip), for a draft checked on every edit; default true.

  The sections and `on_error`: when the check passes, as save would store them
  (the given ones normalized, every node with its id; the others as
  stored, or empty); when it fails, as given.
  """
  @spec validate(map(), keyword()) :: result()
  def validate(attrs, opts) when is_map(attrs) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    actor = Keyword.get(opts, :actor)

    changeset =
      attrs
      |> changeset(
        Keyword.get(opts, :pipeline),
        tenant_id,
        actor,
        opts
        |> Keyword.get(:context, %{})
        |> Map.put(
          ValidateSections.no_plugin_checks_key(),
          not Keyword.get(opts, :plugin_checks, true)
        )
      )

    errors = Enum.map(changeset.errors, &error/1)

    unless errors == [] do
      Logger.info(
        "Pipeline validation for tenant #{tenant_id}: #{Enum.map_join(errors, "; ", & &1.message)}"
      )
    end

    lists = lists(changeset)

    %{
      valid: errors == [],
      errors: errors,
      warnings: Map.get(changeset.context, ValidateSections.warnings_key(), []),
      before: lists["before"],
      implementation: lists["implementation"],
      after: lists["after"],
      on_error: lists["on_error"],
      streaming: if(errors == [], do: streaming(lists, tenant_id))
    }
  end

  defp changeset(attrs, nil, tenant_id, actor, context) do
    attrs = Map.put(drop_key(attrs, :tenant_id), :tenant_id, tenant_id)

    Ash.Changeset.for_create(Pipeline, :create, attrs,
      actor: actor,
      tenant: tenant_id,
      context: context
    )
  end

  defp changeset(attrs, %Pipeline{} = pipeline, tenant_id, actor, context) do
    Ash.Changeset.for_update(pipeline, :update, drop_key(attrs, :tenant_id),
      actor: actor,
      tenant: tenant_id,
      context: context
    )
  end

  defp drop_key(attrs, key), do: attrs |> Map.delete(key) |> Map.delete(Atom.to_string(key))

  # Whether each side's body steps stream (`Runner.body_streaming/1`), from
  # the lists as save would store them.
  defp streaming(lists, tenant_id) do
    lists
    |> Map.new(fn {key, nodes} -> {String.to_existing_atom(key), nodes} end)
    |> Runner.prepare(%{tenant_id: tenant_id, schemas: :newest})
    |> Runner.body_streaming()
  end

  defp lists(changeset) do
    Map.new(Flow.keys(), fn section ->
      nodes =
        case Ash.Changeset.get_attribute(changeset, section) do
          list when is_list(list) -> list
          _ -> []
        end

      {Atom.to_string(section), nodes}
    end)
  end

  defp error(error) do
    field = field(error)
    message = message(error)

    case field in Flow.names() && locate(message) do
      {section, node, text} -> %{field: field, section: section, node: node, message: text}
      _ -> %{field: field, section: nil, node: nil, message: message}
    end
  end

  defp field(%{field: field}) when is_atom(field) and not is_nil(field), do: Atom.to_string(field)
  defp field(%{field: field}) when is_binary(field), do: field
  defp field(%{fields: [field | _]}) when is_atom(field), do: Atom.to_string(field)
  defp field(_error), do: nil

  defp message(%{message: message} = error) when is_binary(message) do
    case Map.get(error, :vars) do
      vars when is_list(vars) and vars != [] -> interpolate(message, vars)
      _ -> message
    end
  end

  defp message(error), do: Exception.message(error)

  defp interpolate(message, vars) do
    Enum.reduce(vars, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  @doc """
  Splits an error message about a node (`"<list> step <id or path>: <text>"`)
  into `{section, node, text}`; a further detail after the node (`"branch
  0: …"`) stays in `text`. Nil for a message in another form.
  """
  @spec locate(String.t()) :: {String.t(), String.t(), String.t()} | nil
  def locate(message) when is_binary(message) do
    case Regex.run(@locate, message, capture: :all_but_first) do
      [section, node, text] -> {section, node, text}
      nil -> nil
    end
  end

  def locate(_message), do: nil
end
