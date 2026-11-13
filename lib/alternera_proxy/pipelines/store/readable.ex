defmodule AlterneraProxy.Pipelines.Store.Readable do
  @moduledoc """
  A store entry's value as the ones who read it see it: a Store step's
  `get` and `list`, Lua's `store.get` and `store.list`, the MCP store
  tools and the Stores tab.

  Most entries are plain data already (`Store.plain/1` let them in). The
  entries the caches keep under `$cache/` are not:

    * a cache container's entry (kind `:cache`) is the replayed edits of
      its steps (`Store.Delta`): maps with atom keys, header edits such as
      `{:set, "Name", value}`, a last value `{:set, value}` or `:unset`, a
      body `{:inline, binary}`. `plain/2` gives it as plain data: a tuple
      becomes a list (`["set", "Name", value]`), an atom a string, a body
      its bytes, a date or time its ISO 8601 text, a struct with a text
      form (`URI`, `Decimal`) that text and any other struct its fields; a
      `Jason.OrderedObject` keeps its order. No two keys of a map merge:
      a string key keeps its text, and another key whose text is taken
      (`:x` beside `"x"`, `:"1"` beside `1`) takes its `inspect/1`
      (`":x"`), then that with `~2`, `~3`.
    * a response cache's entry (kind `:response`) holds a body kept in a
      file as `{:file, path, size}`: it shows as nil, with its size as
      `"body_bytes"` (`ResponseFill.plain/1`), and the file is not read.

  A value whose kind is not known (`:unknown`: a listing from a node that
  sent none) gets both.

  A term with no plain form (a pid, a reference, a function) becomes its
  `inspect/1` in both.

  `json/2` is `plain/2` that `Jason` can always encode, made in the same
  walk, for the screens and tools that show a value as JSON: a binary that
  is not UTF-8 (a gzipped body) becomes `%{"binary_bytes" => size}`.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Store.ResponseFill

  @temporal [DateTime, NaiveDateTime, Date, Time]

  @doc "The value of an entry of `kind` as plain data."
  @spec plain(atom(), term()) :: term()
  def plain(kind, value), do: readable(kind, value, :plain)

  @doc "The value of an entry of `kind` as data `Jason.encode/1` takes."
  @spec json(atom(), term()) :: term()
  def json(kind, value), do: readable(kind, value, :json)

  defp readable(:cache, value, mode), do: walk(value, mode)
  defp readable(:unknown, value, mode), do: value |> ResponseFill.plain() |> walk(mode)

  # Plain data already: only a JSON view has anything to replace.
  defp readable(_kind, value, :plain), do: ResponseFill.plain(value)
  defp readable(_kind, value, :json), do: value |> ResponseFill.plain() |> walk(:json)

  defp walk(%Jason.OrderedObject{values: values} = object, mode) do
    %{object | values: walk_pairs(values, mode)}
  end

  defp walk(%module{} = value, _mode) when module in @temporal, do: module.to_iso8601(value)

  defp walk(%_{} = struct, mode) do
    case String.Chars.impl_for(struct) && text(struct) do
      text when is_binary(text) ->
        text

      _none ->
        struct |> Map.from_struct() |> Map.drop([:__meta__, :__metadata__]) |> walk(mode)
    end
  end

  defp walk(map, mode) when is_map(map) do
    map |> walk_pairs(mode) |> Map.new()
  end

  defp walk(list, mode) when is_list(list), do: walk_list(list, mode)

  # A body the delta read (`Plugin.Body`).
  defp walk({:inline, bytes}, mode) when is_binary(bytes), do: walk(bytes, mode)

  defp walk({:file, path, size}, _mode) when is_binary(path) and is_integer(size),
    do: %{"body" => nil, "body_bytes" => size}

  defp walk(tuple, mode) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> walk(mode)

  defp walk(bytes, :json) when is_binary(bytes) do
    if String.valid?(bytes), do: bytes, else: %{"binary_bytes" => byte_size(bytes)}
  end

  defp walk(value, _mode) when is_boolean(value) or is_nil(value), do: value
  defp walk(atom, _mode) when is_atom(atom), do: Atom.to_string(atom)
  defp walk(value, _mode) when is_binary(value) or is_number(value), do: value
  # A pid, reference, port or function: no plain or JSON form.
  defp walk(value, _mode), do: inspect(value)

  # An improper list's tail becomes its last element.
  defp walk_list([], _mode), do: []

  defp walk_list([head | tail], mode) when is_list(tail),
    do: [walk(head, mode) | walk_list(tail, mode)]

  defp walk_list([head | tail], mode), do: [walk(head, mode), walk(tail, mode)]

  # A struct's text form; one whose `to_string/1` raises shows its fields.
  defp text(struct) do
    to_string(struct)
  rescue
    error ->
      Logger.warning(
        "Store.Readable: to_string of a #{inspect(struct.__struct__)} raised " <>
          "#{Exception.message(error)}; showing its fields"
      )

      nil
  end

  # The pairs of a map or an ordered object, in their order, each key made
  # text that no other key of the same pairs has: a string key keeps its
  # text, then each other key takes the first of its text (`:x` and `1`
  # give `"x"` and `"1"`), its `inspect/1` and that with `~2`, `~3`… that
  # is still free, so no two keys merge and no value is lost.
  defp walk_pairs(pairs, mode) do
    names = key_names(pairs, mode)
    Enum.map(pairs, fn {k, v} -> {Map.fetch!(names, k), walk(v, mode)} end)
  end

  defp key_names(pairs, mode) do
    {kept, others} = Enum.split_with(pairs, fn {k, _v} -> kept_key?(k, mode) end)
    names = Map.new(kept, fn {k, _v} -> {k, k} end)
    taken = MapSet.new(Map.values(names))

    {names, _taken} =
      Enum.reduce(others, {names, taken}, fn {k, _v}, {names, taken} ->
        if Map.has_key?(names, k) do
          {names, taken}
        else
          name = free_name(candidates(k), taken)
          {Map.put(names, k, name), MapSet.put(taken, name)}
        end
      end)

    names
  end

  defp kept_key?(key, :json) when is_binary(key), do: String.valid?(key)
  defp kept_key?(key, :plain), do: is_binary(key)
  defp kept_key?(_key, _mode), do: false

  defp candidates(key) when is_atom(key) or is_number(key), do: [to_string(key), inspect(key)]
  defp candidates(key), do: [inspect(key)]

  defp free_name(candidates, taken) do
    case Enum.find(candidates, &(not MapSet.member?(taken, &1))) do
      nil -> numbered(List.last(candidates), taken, 2)
      name -> name
    end
  end

  defp numbered(base, taken, n) do
    name = "#{base}~#{n}"
    if MapSet.member?(taken, name), do: numbered(base, taken, n + 1), else: name
  end
end
