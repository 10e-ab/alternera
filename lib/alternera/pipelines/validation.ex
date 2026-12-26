defmodule Alternera.Pipelines.Validation do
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

  alias Alternera.Pipelines.Access
  alias Alternera.Pipelines.Changes.ValidateSections
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Runner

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
    changeset = checked(attrs, opts)

    errors =
      changeset.errors
      |> Enum.map(&error/1)
      |> Enum.map(&access_words(&1, attrs))
      |> uniq_access()

    unless errors == [] do
      Logger.info(
        "Validation of #{ValidateSections.log_label(changeset)}: " <>
          Enum.map_join(errors, "; ", & &1.message)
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

  @doc """
  `validate/2` (the same options) for a save that is not the pipeline's own
  but must pass as one (`Changes.ValidateRequestDraft`): `{:ok, warnings}`,
  or `{:error, errors}` with the action's errors as they are, for that
  save's changeset to carry.
  """
  @spec check(map(), keyword()) :: {:ok, [String.t()]} | {:error, [Exception.t()]}
  def check(attrs, opts) when is_map(attrs) do
    case checked(attrs, opts) do
      %{errors: []} = changeset ->
        {:ok, Map.get(changeset.context, ValidateSections.warnings_key(), [])}

      %{errors: errors} ->
        {:error, errors}
    end
  end

  # The save's changeset, checked but not run.
  defp checked(attrs, opts) do
    context =
      opts
      |> Keyword.get(:context, %{})
      |> Map.put(
        ValidateSections.no_plugin_checks_key(),
        not Keyword.get(opts, :plugin_checks, true)
      )

    changeset(
      attrs,
      Keyword.get(opts, :pipeline),
      Keyword.fetch!(opts, :tenant_id),
      Keyword.get(opts, :actor),
      context
    )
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

  @access_lists ["access_groups", "access_scopes"]

  # A list longer than the resource takes is reported as Ash's "Invalid
  # value provided for …" with the whole list; it is said as the editor
  # says it (`at most 32 groups`).
  defp access_words(%{field: field, message: "Invalid value provided for" <> _} = error, attrs)
       when field in ["access_groups", "access_scopes", "access_clients"] do
    atom = String.to_existing_atom(field)
    values = Map.get(attrs, atom, Map.get(attrs, field))
    %{error | message: Access.count_problem(atom, values) || error.message}
  end

  # A group name or scope the resource refuses is reported item by item, as
  # its pattern (`must match the pattern ~r/…/`) and, past 64 characters,
  # its length too; it is said in words instead, the words the editor's own
  # check uses (`Access.groups_problem/1`), so the two read the same and a
  # reader need not decode a regex. Every item's error becomes the one
  # message naming them all, which `uniq_access/1` keeps once.
  defp access_words(%{field: field, message: message} = error, attrs)
       when field in @access_lists do
    if item_error?(message) do
      values = Map.get(attrs, String.to_existing_atom(field), Map.get(attrs, field))

      problem =
        if field == "access_groups",
          do: Access.groups_problem(values),
          else: Access.scopes_problem(values)

      if is_nil(problem) do
        # The resource refused an item the editor's words find nothing wrong
        # with: the two checks disagree, so the resource's message stands.
        Logger.warning(
          "Pipeline validation: the resource refused #{field} (#{message}) but " <>
            "Access finds no problem with #{inspect(values)}"
        )
      end

      %{error | message: problem || message}
    else
      error
    end
  end

  defp access_words(error, _attrs), do: error

  defp item_error?("must match the pattern" <> _), do: true
  defp item_error?("length must be" <> _), do: true
  defp item_error?(_message), do: false

  # Drops an access list's repeated message; every other error stays as it is.
  defp uniq_access(errors) do
    {kept, _seen} =
      Enum.reduce(errors, {[], MapSet.new()}, fn error, {kept, seen} ->
        key = {error.field, error.message}

        cond do
          error.field not in @access_lists -> {[error | kept], seen}
          MapSet.member?(seen, key) -> {kept, seen}
          true -> {[error | kept], MapSet.put(seen, key)}
        end
      end)

    Enum.reverse(kept)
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
