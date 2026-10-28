defmodule AlterneraProxy.Plugins.Map.Mapper do
  @moduledoc """
  Runs a compiled Map step (`Plugins.Map.Settings`) on a decoded body.

  The body is decoded with `objects: :ordered_objects`: objects stay
  `Jason.OrderedObject`, so key order and duplicate keys survive, and
  decoding is faster than into maps. Each element (or the root object
  without `each`) becomes a new object built from the compiled tree, in
  the tree's key order:

    * a `from` field reads its path under the element; a missing or null
      value takes the field's `default` when it has one;
    * a `value` field is its literal;
    * what is still null is written as null (`missing: :null`, the
      default) or left out with its key (`missing: :omit`); an
      object every field of which was left out is left out too.

  A one-element array maps to a one-element array, and an element that is
  not an object maps like an object without the fields (all missing).
  """

  alias AlterneraProxy.Plugins.JsonPath
  alias Jason.OrderedObject

  @doc """
  Maps `body` with compiled `opts`. Returns `{:ok, new_body, summary}`, or
  `{:skip, reason}` when the body is not JSON (`:not_json`), `each` does not
  lead to an array (`:each_not_an_array`), or without `each` the root is not
  an object (`:not_an_object`).
  """
  @spec run(binary(), map()) :: {:ok, binary(), map()} | {:skip, atom()}
  def run(body, opts) do
    case JsonPath.decode(body) do
      {:ok, json} -> map_json(json, opts)
      {:error, _reason} -> {:skip, :not_json}
    end
  end

  defp map_json(json, %{each: nil} = opts) do
    case json do
      %OrderedObject{} -> {:ok, encode(object(opts.tree, json, opts.missing)), %{}}
      _other -> {:skip, :not_an_object}
    end
  end

  defp map_json(json, %{each: each} = opts) do
    case JsonPath.fetch(json, each) do
      {:ok, list} when is_list(list) ->
        mapped = Enum.map(list, &object(opts.tree, &1, opts.missing))

        result =
          case opts.output do
            :array -> mapped
            :in_place -> replace(json, each, mapped)
          end

        {:ok, encode(result), %{items: length(mapped)}}

      _other ->
        {:skip, :each_not_an_array}
    end
  end

  @doc """
  One decoded element mapped and encoded, as `run/2` maps each element of
  `each`: the streamed path (`Plugins.Map`'s `stream_chunk/2`) maps a root
  array an element at a time through this.
  """
  @spec element(term(), map()) :: binary()
  def element(json, opts), do: encode(object(opts.tree, json, opts.missing))

  # Every value came from `Jason.decode` or a literal `init/1` decoded, so
  # encoding cannot fail; a failure would be a bug, and the runner records
  # a raise as the step's failure.
  defp encode(json), do: json |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()

  defp object(tree, element, missing),
    do: %OrderedObject{values: entries(tree, element, missing)}

  defp entries([], _element, _missing), do: []

  defp entries([{key, node} | rest], element, missing) do
    case {value(node, element, missing), missing} do
      {:omit, _missing} -> entries(rest, element, missing)
      {nil, :omit} -> entries(rest, element, missing)
      {value, _missing} -> [{key, value} | entries(rest, element, missing)]
    end
  end

  defp value({:from, path, default}, element, _missing) do
    case {JsonPath.fetch(element, path), default} do
      {{:ok, nil}, {:default, value}} -> value
      {:error, {:default, value}} -> value
      {{:ok, value}, _default} -> value
      {:error, :none} -> nil
    end
  end

  defp value({:value, value}, _element, _missing), do: value

  defp value({:object, tree}, element, :omit) do
    case entries(tree, element, :omit) do
      [] -> :omit
      values -> %OrderedObject{values: values}
    end
  end

  defp value({:object, tree}, element, missing), do: object(tree, element, missing)

  # Puts `value` at `path`, which `JsonPath.fetch/2` has just found, so
  # every step along it exists. The first occurrence of a duplicate key is
  # the one replaced, as it is the one read.
  defp replace(_json, [], value), do: value

  defp replace(%OrderedObject{values: values} = object, [key | rest], value) do
    {before, [{^key, child} | after_key]} = Enum.split_while(values, fn {k, _v} -> k != key end)
    %{object | values: before ++ [{key, replace(child, rest, value)} | after_key]}
  end

  defp replace(list, [segment | rest], value) when is_list(list) do
    {:ok, i} = JsonPath.index(segment, list)
    List.update_at(list, i, &replace(&1, rest, value))
  end
end
