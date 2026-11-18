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
  `_` and `-`), and whatever lies past 4 levels or 200 paths are left
  out without a word. Properties written beside a `$ref` count with those
  of what it stands for, and a versioned name (`name@1.2.0`) is read as
  `lookup` reads it, so a pin suggests its release's fields. An array's
  items are not walked: a template reads an array by index, which no
  schema names.
  """

  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure

  @max_depth 4
  @max_paths 200
  @segment ~r/\A[A-Za-z0-9_-]+\z/

  @typedoc "A field's path below the value, and its declared type or nil."
  @type field :: {String.t(), String.t() | nil}

  @doc "The fields `schema` declares, each level sorted by name, a parent before its fields."
  @spec of(term(), Closure.lookup()) :: [field()]
  def of(schema, lookup) when is_map(schema) and is_function(lookup, 1) do
    schema
    |> walk(schema, lookup, [], 1, MapSet.new())
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@max_paths)
  end

  def of(_schema, _lookup), do: []

  # A schema's fields: those of what its `$ref` stands for, then those
  # written beside the `$ref`, which apply as well.
  defp walk(schema, root, lookup, prefix, depth, seen) do
    {target, target_root, target_seen} = deref(schema, root, lookup, seen)

    walk_resolved(target, target_root, lookup, prefix, depth, target_seen) ++
      beside_ref(schema, root, lookup, prefix, depth, seen)
  end

  defp beside_ref(%{"$ref" => _ref} = schema, root, lookup, prefix, depth, seen)
       when map_size(schema) > 1,
       do: walk_resolved(Map.delete(schema, "$ref"), root, lookup, prefix, depth, seen)

  defp beside_ref(_schema, _root, _lookup, _prefix, _depth, _seen), do: []

  defp walk_resolved(_schema, _root, _lookup, _prefix, depth, _seen) when depth > @max_depth,
    do: []

  defp walk_resolved(schema, root, lookup, prefix, depth, seen) do
    own =
      case Map.get(schema, "properties") do
        properties when is_map(properties) ->
          for {name, sub} <- properties, Regex.match?(@segment, name), is_map(sub) do
            {name, sub}
          end
          |> Enum.sort_by(fn {name, _sub} -> name end)

        _none ->
          []
      end

    fields =
      Enum.flat_map(own, fn {name, sub} ->
        path = prefix ++ [name]
        {resolved, sub_root, sub_seen} = deref(sub, root, lookup, seen)

        [{Enum.join(path, "."), type(Map.delete(sub, "$ref")) || type(resolved)}] ++
          walk_resolved(resolved, sub_root, lookup, path, depth + 1, sub_seen) ++
          beside_ref(sub, root, lookup, path, depth + 1, seen)
      end)

    combined =
      for key <- ["allOf"],
          parts = Map.get(schema, key),
          is_list(parts),
          part <- parts,
          is_map(part),
          field <- walk(part, root, lookup, prefix, depth, seen),
          do: field

    fields ++ combined
  end

  # A `$ref` followed to what it stands for, with the document it is read
  # in (a registry body is a document of its own); once per reference on a
  # path, so a cycle ends. Anything else, or one that does not resolve,
  # stands for nothing more.
  defp deref(%{"$ref" => ref} = schema, root, lookup, seen) when is_binary(ref) do
    cond do
      MapSet.member?(seen, ref) ->
        {%{}, root, seen}

      # The name as written, with any version: `lookup` reads the
      # release a version names (`SchemaRegistry.lookup/2`).
      String.starts_with?(ref, Closure.prefix()) ->
        name = String.replace_prefix(ref, Closure.prefix(), "")

        case lookup.(name) do
          {:ok, body} when is_map(body) -> deref(body, body, lookup, MapSet.put(seen, ref))
          _missing -> {Map.delete(schema, "$ref"), root, seen}
        end

      String.starts_with?(ref, "#/") ->
        path = ref |> String.replace_prefix("#/", "") |> String.split("/")

        case get_in(root, path) do
          target when is_map(target) -> deref(target, root, lookup, MapSet.put(seen, ref))
          _missing -> {Map.delete(schema, "$ref"), root, seen}
        end

      true ->
        {Map.delete(schema, "$ref"), root, seen}
    end
  end

  defp deref(schema, root, _lookup, seen), do: {schema, root, seen}

  defp type(%{"type" => type}) when is_binary(type), do: type

  defp type(%{"type" => types}) when is_list(types),
    do: types |> Enum.filter(&is_binary/1) |> Enum.join(" or ")

  defp type(%{"properties" => _}), do: "object"
  defp type(_schema), do: nil
end
