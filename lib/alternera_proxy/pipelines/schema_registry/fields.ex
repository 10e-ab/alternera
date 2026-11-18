defmodule AlterneraProxy.Pipelines.SchemaRegistry.Fields do
  @moduledoc """
  The fields a JSON Schema declares, as dotted paths, for the editors'
  `${input.<name>.<field>}` suggestions: each name under `properties`,
  and the properties of an object property below it, through `allOf`,
  local `$ref`s (`#/$defs/…`, `#/definitions/…`) and `registry:` names,
  which `lookup` (`Closure.lookup()`) reads. Names only, never examples or
  defaults.

  A suggestion is a hint, not a check: a reference that does not resolve,
  a cycle, a name that is not a template path segment (letters, digits,
  `_` and `-`), and whatever lies past 4 levels, 200 paths or 1,000
  schemas walked are left out without a word; each registry name is read
  once. Properties written beside a `$ref` count with those
  of what it stands for, and a versioned name (`name@1.2.0`) is read as
  `lookup` reads it, so a pin suggests its release's fields. An array's
  items are not walked: a template reads an array by index, which no
  schema names.
  """

  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure

  @max_depth 4
  @max_paths 200
  # Schemas walked in all, `allOf` parts and references included: a part
  # or a reference adds no level, so a schema whose references fan out
  # could otherwise take time far past the paths it gives.
  @max_visits 1_000
  @segment ~r/\A[A-Za-z0-9_-]+\z/

  @typedoc "A field's path below the value, and its declared type or nil."
  @type field :: {String.t(), String.t() | nil}

  @doc "The fields `schema` declares, each level sorted by name, a parent before its fields."
  @spec of(term(), Closure.lookup()) :: [field()]
  def of(schema, lookup) when is_map(schema) and is_function(lookup, 1) do
    # What the walk has given and spent so far, and each registry name it
    # read (a name a schema refers to many times is read once).
    state = %{fields: [], paths: MapSet.new(), visits: 0, lookup: lookup, read: %{}}

    schema
    |> walk(schema, [], 1, MapSet.new(), state)
    |> Map.fetch!(:fields)
    |> Enum.reverse()
  end

  def of(_schema, _lookup), do: []

  # A schema's fields: those of what its `$ref` stands for, then those
  # written beside the `$ref`, which apply as well.
  defp walk(schema, root, prefix, depth, seen, state) do
    {target, target_root, target_seen, state} = deref(schema, root, seen, state)

    state
    |> walk_resolved(target, target_root, prefix, depth, target_seen)
    |> beside_ref(schema, root, prefix, depth, seen)
  end

  defp beside_ref(state, %{"$ref" => _ref} = schema, root, prefix, depth, seen)
       when map_size(schema) > 1,
       do: walk_resolved(state, Map.delete(schema, "$ref"), root, prefix, depth, seen)

  defp beside_ref(state, _schema, _root, _prefix, _depth, _seen), do: state

  defp walk_resolved(state, schema, root, prefix, depth, seen) do
    if depth > @max_depth or spent?(state) do
      state
    else
      state = %{state | visits: state.visits + 1}

      state =
        schema
        |> own_properties()
        |> Enum.reduce(state, fn {name, sub}, state ->
          path = prefix ++ [name]
          {resolved, sub_root, sub_seen, state} = deref(sub, root, seen, state)

          state
          |> emit(Enum.join(path, "."), type(Map.delete(sub, "$ref")) || type(resolved))
          |> walk_resolved(resolved, sub_root, path, depth + 1, sub_seen)
          |> beside_ref(sub, root, path, depth + 1, seen)
        end)

      case Map.get(schema, "allOf") do
        parts when is_list(parts) ->
          parts
          |> Enum.filter(&is_map/1)
          |> Enum.reduce(state, &walk(&1, root, prefix, depth, seen, &2))

        _none ->
          state
      end
    end
  end

  defp own_properties(schema) do
    case Map.get(schema, "properties") do
      properties when is_map(properties) ->
        for({name, sub} <- properties, Regex.match?(@segment, name), is_map(sub), do: {name, sub})
        |> Enum.sort_by(fn {name, _sub} -> name end)

      _none ->
        []
    end
  end

  # A path once, the first time it is reached, while the paths last.
  defp emit(state, path, type) do
    if spent?(state) or MapSet.member?(state.paths, path),
      do: state,
      else: %{state | fields: [{path, type} | state.fields], paths: MapSet.put(state.paths, path)}
  end

  defp spent?(state), do: MapSet.size(state.paths) >= @max_paths or state.visits >= @max_visits

  # A `$ref` followed to what it stands for, with the document it is read
  # in (a registry body is a document of its own); once per reference on a
  # path, so a cycle ends. Anything else, or one that does not resolve,
  # stands for nothing more.
  defp deref(%{"$ref" => ref} = schema, root, seen, state) when is_binary(ref) do
    cond do
      MapSet.member?(seen, ref) ->
        {%{}, root, seen, state}

      # The name as written, with any version: `lookup` reads the
      # release a version names (`SchemaRegistry.lookup/2`).
      String.starts_with?(ref, Closure.prefix()) ->
        name = String.replace_prefix(ref, Closure.prefix(), "")
        {found, state} = read(name, state)

        case found do
          {:ok, body} when is_map(body) -> deref(body, body, MapSet.put(seen, ref), state)
          _missing -> {Map.delete(schema, "$ref"), root, seen, state}
        end

      String.starts_with?(ref, "#/") ->
        path = ref |> String.replace_prefix("#/", "") |> String.split("/")

        case get_in(root, path) do
          target when is_map(target) -> deref(target, root, MapSet.put(seen, ref), state)
          _missing -> {Map.delete(schema, "$ref"), root, seen, state}
        end

      true ->
        {Map.delete(schema, "$ref"), root, seen, state}
    end
  end

  defp deref(schema, root, seen, state), do: {schema, root, seen, state}

  defp read(name, %{read: read} = state) do
    case Map.fetch(read, name) do
      {:ok, found} ->
        {found, state}

      :error ->
        found = state.lookup.(name)
        {found, %{state | read: Map.put(read, name, found)}}
    end
  end

  defp type(%{"type" => type}) when is_binary(type), do: type

  defp type(%{"type" => types}) when is_list(types),
    do: types |> Enum.filter(&is_binary/1) |> Enum.join(" or ")

  defp type(%{"properties" => _}), do: "object"
  defp type(_schema), do: nil
end
