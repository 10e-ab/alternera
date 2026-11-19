defmodule AlterneraProxy.Pipelines.ApiDefinitions.ReadWriteOnly do
  @moduledoc """
  A schema as one direction of an operation sees it. OpenAPI says a
  `readOnly` property is not sent in a request and a `writeOnly` one is
  not returned in a response, and that a `required` naming one applies
  only to the other direction. JSON Schema validators hold `required`
  regardless, so `for_direction/2` takes those names out of `required`:
  a request body that leaves out a required `readOnly` `id`, or a
  response that leaves out a required `writeOnly` `password`, fits.

  A property is marked where it is declared (`"id": {"readOnly": true,
  …}`), by the schema it refers to (`"id": {"$ref": "#/$defs/Id"}` whose
  target says `readOnly`, through any number of `$ref`s), by any part of
  an `allOf` around it, or by every choice of an `anyOf`/`oneOf` but a
  `{"type": "null"}` one (the nullable form). A `$ref` is a JSON pointer
  from the current resource (the root, or the nearest schema with an
  `$id`) or an embedded schema by its `$id`.

  A `required` loses the names marked among the properties of its own
  object and of everything that object is composed of: the parts of its
  `allOf` and their `$ref`s, so `allOf: [{$ref: NewPet}, {required:
  [id]}]` drops `id` when `NewPet` declares it `readOnly`. A property sent
  the wrong way is not refused: OpenAPI says it SHOULD NOT be sent, not
  MUST NOT.

  `Compile` runs it on every request body and response schema, and
  `Answers` on the response schema it checks a Respond step's body
  against, so every check of a body (Validate API, the examples' fit,
  the drift from traffic and the drift report's Answers, a Try's
  Expected panel) holds the direction. Pure.
  """

  # Keywords whose value is data, not a schema: nothing under them is
  # changed.
  @data_keys ~w(const enum examples example default)

  # Keywords whose value maps names to schemas: the names are not
  # keywords, so a property called `default` is a schema like any other.
  @name_maps ~w(properties patternProperties $defs definitions dependentSchemas)

  @doc """
  `schema` (self-contained, as `Compile` makes it) with each `required`
  name that `direction` leaves out removed: `readOnly` ones for
  `:request`, `writeOnly` ones for `:response`.
  """
  @spec for_direction(map(), :request | :response) :: map()
  def for_direction(schema, direction) when is_map(schema) do
    flag = if direction == :request, do: "readOnly", else: "writeOnly"
    walk(schema, %{root: schema, ids: ids(schema), flag: flag, inherited: MapSet.new()})
  end

  # `inherited` holds the names marked in the composition an `allOf`
  # part belongs to; it reaches that part only, not the schemas under it.
  defp walk(%{} = node, ctx) do
    ctx = if is_binary(node["$id"]), do: %{ctx | root: node}, else: ctx
    marks = MapSet.union(ctx.inherited, composed_marks(node, ctx))
    inner = %{ctx | inherited: MapSet.new()}

    node
    |> Map.new(fn
      {key, value} when key in @data_keys ->
        {key, value}

      {key, %{} = named} when key in @name_maps ->
        {key, Map.new(named, fn {name, schema} -> {name, walk(schema, inner)} end)}

      {"allOf", parts} when is_list(parts) ->
        {"allOf", Enum.map(parts, &walk(&1, %{inner | inherited: marks}))}

      {key, value} ->
        {key, walk(value, inner)}
    end)
    |> drop_required(marks)
  end

  defp walk(list, ctx) when is_list(list), do: Enum.map(list, &walk(&1, ctx))
  defp walk(other, _ctx), do: other

  defp drop_required(%{"required" => [_ | _] = required} = walked, marks) do
    case Enum.reject(required, &MapSet.member?(marks, &1)) do
      ^required -> walked
      [] -> Map.delete(walked, "required")
      kept -> Map.put(walked, "required", kept)
    end
  end

  defp drop_required(walked, _marks), do: walked

  # The marked property names of `node` and of what it is composed of
  # (its `allOf` parts and its `$ref`, followed). Only an object that
  # has a `required` or an `allOf` needs them.
  defp composed_marks(%{} = node, ctx) do
    if match?(%{"required" => [_ | _]}, node) or is_list(node["allOf"]),
      do: composed_marks(node, ctx, MapSet.new()),
      else: MapSet.new()
  end

  defp composed_marks(%{} = node, ctx, seen) do
    own =
      case node["properties"] do
        %{} = properties ->
          for {name, property} <- properties,
              marked?(property, ctx, MapSet.new()),
              into: MapSet.new(),
              do: name

        _other ->
          MapSet.new()
      end

    parts = if is_list(node["allOf"]), do: node["allOf"], else: []

    parts
    |> Enum.reduce(own, &MapSet.union(&2, composed_marks(&1, ctx, seen)))
    |> MapSet.union(
      follow(node, ctx, seen, MapSet.new(), fn target, ctx, seen ->
        composed_marks(target, ctx, seen)
      end)
    )
  end

  defp composed_marks(_node, _ctx, _seen), do: MapSet.new()

  defp marked?(%{} = schema, %{flag: flag} = ctx, seen) do
    schema[flag] == true or
      follow(schema, ctx, seen, false, &marked?/3) or
      any_part?(schema["allOf"], ctx, seen) or
      every_choice?(schema["anyOf"], ctx, seen) or
      every_choice?(schema["oneOf"], ctx, seen)
  end

  defp marked?(_schema, _ctx, _seen), do: false

  defp any_part?(parts, ctx, seen) when is_list(parts),
    do: Enum.any?(parts, &marked?(&1, ctx, seen))

  defp any_part?(_parts, _ctx, _seen), do: false

  # Every choice but a null one: `anyOf: [{$ref: Id}, {type: null}]`.
  defp every_choice?(choices, ctx, seen) when is_list(choices) do
    case Enum.reject(choices, &match?(%{"type" => "null"}, &1)) do
      [] -> false
      rest -> Enum.all?(rest, &marked?(&1, ctx, seen))
    end
  end

  defp every_choice?(_choices, _ctx, _seen), do: false

  # `fun` on the target of `schema`'s `$ref`, or `none` when it has none,
  # it does not resolve or the walk is already inside it (a cycle).
  defp follow(%{"$ref" => ref}, ctx, seen, none, fun) when is_binary(ref) do
    with false <- MapSet.member?(seen, ref),
         {%{} = target, ctx} <- resolve(ref, ctx) do
      fun.(target, ctx, MapSet.put(seen, ref))
    else
      _other -> none
    end
  end

  defp follow(_schema, _ctx, _seen, none, _fun), do: none

  defp resolve("#" <> pointer, ctx), do: {pointer(ctx.root, pointer), ctx}

  defp resolve(ref, ctx) do
    {id, pointer} =
      case String.split(ref, "#", parts: 2) do
        [id] -> {id, ""}
        [id, pointer] -> {id, pointer}
      end

    case ctx.ids[id] do
      %{} = root -> {pointer(root, pointer), %{ctx | root: root}}
      _other -> nil
    end
  end

  defp pointer(root, pointer) do
    pointer
    |> String.trim_leading("/")
    |> String.split("/", trim: true)
    |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
    |> Enum.reduce_while(root, fn key, at ->
      case at do
        %{^key => next} -> {:cont, next}
        _other -> {:halt, nil}
      end
    end)
  end

  # Every embedded schema with an `$id`, at any depth under `$defs`.
  defp ids(%{} = schema) do
    defs = Map.merge(map_or_empty(schema["$defs"]), map_or_empty(schema["definitions"]))

    Enum.reduce(defs, %{}, fn
      {_name, %{"$id" => id} = embedded}, acc when is_binary(id) ->
        acc |> Map.put(id, embedded) |> Map.merge(ids(embedded))

      {_name, %{} = embedded}, acc ->
        Map.merge(acc, ids(embedded))

      _other, acc ->
        acc
    end)
  end

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}
end
