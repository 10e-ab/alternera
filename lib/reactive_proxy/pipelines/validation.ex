defmodule ReactiveProxy.Pipelines.Validation do
  @moduledoc """
  Checks a pipeline as a save would, without saving: the MCP tool
  `validate_pipeline`, the JSON:API route
  `POST /tenants/:tenant_id/pipelines/validate` and the editor's save
  errors share it.

  `validate/2` builds the changeset the `:create` action (or, given a
  stored pipeline, the `:update` action) would build, so every change
  that checks a write runs exactly as on save: the match conditions
  (`Changes.ValidateConditions`), the sections with every node, plugin
  setting, container and id (`Changes.ValidateSections`, through
  `Pipelines.SectionsCheck`), the called pipelines' existence, the linked
  exchange. The changeset is never submitted, so nothing is written and no
  policy is asked. What only the database decides (a name another
  pipeline of the tenant already has) is not checked.

  Errors are keyed: `field` (the input it is about), and for a section
  error the `section` and the `node` (the node's id, or its path such as
  `on_receive/2` when it has none) with the message's own text.
  `locate/1` reads a section message in the form `SectionsCheck` writes
  it, `"<section> step <id or path>: <text>"`.
  """

  require Logger

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.Sections

  @type error :: %{
          field: String.t() | nil,
          section: String.t() | nil,
          node: String.t() | nil,
          message: String.t()
        }

  @type result :: %{
          valid: boolean(),
          errors: [error()],
          sections: %{String.t() => [map()]},
          streaming: %{request: term(), response: term()} | nil
        }

  @locate ~r/\A(on_receive|on_send|on_error) step (\S+?)(?::\s|\s)(.*)\z/s

  @doc """
  Checks `attrs` (atom or string keys, the inputs of the create or update
  action) as a save would.

  Options:

    * `:tenant_id` — the pipeline's tenant (required);
    * `:pipeline` — the stored pipeline; the check is then the update's:
      only the given fields change, and a stored step left as it was is
      exempt as on save;
    * `:actor` — passed to the changeset (no policy is checked).

  `sections` holds every section: when the check passes, as save would
  store it (the given ones normalized, every node with its id; the others
  as stored, or empty); when it fails, as given.
  """
  @spec validate(map(), keyword()) :: result()
  def validate(attrs, opts) when is_map(attrs) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    actor = Keyword.get(opts, :actor)
    changeset = changeset(attrs, Keyword.get(opts, :pipeline), tenant_id, actor)
    errors = Enum.map(changeset.errors, &error/1)

    unless errors == [] do
      Logger.info(
        "Pipeline validation for tenant #{tenant_id}: #{Enum.map_join(errors, "; ", & &1.message)}"
      )
    end

    sections = sections(changeset)

    %{
      valid: errors == [],
      errors: errors,
      sections: sections,
      streaming: if(errors == [], do: streaming(sections, tenant_id))
    }
  end

  defp changeset(attrs, nil, tenant_id, actor) do
    attrs = Map.put(drop_key(attrs, :tenant_id), :tenant_id, tenant_id)
    Ash.Changeset.for_create(Pipeline, :create, attrs, actor: actor, tenant: tenant_id)
  end

  defp changeset(attrs, %Pipeline{} = pipeline, tenant_id, actor) do
    Ash.Changeset.for_update(pipeline, :update, drop_key(attrs, :tenant_id),
      actor: actor,
      tenant: tenant_id
    )
  end

  defp drop_key(attrs, key), do: attrs |> Map.delete(key) |> Map.delete(Atom.to_string(key))

  # Whether each side's body steps stream (`Runner.body_streaming/1`), from
  # the sections as save would store them.
  defp streaming(sections, tenant_id) do
    sections
    |> Map.new(fn {key, nodes} -> {String.to_existing_atom(key), nodes} end)
    |> Runner.prepare(%{tenant_id: tenant_id})
    |> Runner.body_streaming()
  end

  defp sections(changeset) do
    Map.new(Sections.keys(), fn section ->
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

    case field in Sections.names() && locate(message) do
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
  Splits a section error message (`"<section> step <id or path>: <text>"`)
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
