defmodule AlterneraProxy.Metadata do
  @moduledoc """
  The mechanics of a declared metadata vocabulary: a struct whose facts are
  listed in a table, each with its type, its merge rule and whether it is
  persisted. `Proxy.ExchangeMetadata` is the first vocabulary; a recorded
  record that wants one (a WebSocket session) declares a struct and a
  table and delegates here.

  A fact is **set-only**: a producer adds it, nothing removes it, and two
  copies merge by the fact's rule:

    * `:once` — the first value that differs from the default stays; a
      second, different value raises (two producers for one fact is a
      programming error);
    * `:or` — a boolean that only goes from false to true;
    * `:union` — a set (a list of atoms from the fact's vocabulary), in
      the order its members first appeared;
    * `:sum` — integers added up, nil counting as 0;
    * `:last` — the later value.

  Types: `:boolean`, `:integer`, `:atom`, `:binary`, `:uuid` (a string),
  `:datetime`, `{:enum, values}`, `{:set, members}` and `{:map, keys}` (a
  map with exactly those atom keys). A fact absent from the table, or a
  value outside its type, raises `ArgumentError`.

  `facts/2` is the one writer of the persisted form (string keys, JSON
  values, defaults left out) and `get/3` the one reader, of a struct or of
  such a map read back from the database, so no caller ever spells a key
  twice.
  """

  @type merge :: :once | :or | :union | :sum | :last
  @type type ::
          :boolean
          | :integer
          | :atom
          | :binary
          | :uuid
          | :datetime
          | {:enum, [term()]}
          | {:set, [atom()]}
          | {:map, [atom()]}
  @type spec :: %{type: type(), merge: merge(), persist: boolean()}
  @type table :: %{atom() => spec()}

  @doc "Sets `key` to `value` in `meta` by the fact's merge rule."
  @spec put(struct(), table(), atom(), term()) :: struct()
  def put(meta, table, key, value) do
    spec = spec!(table, key)
    check!(key, spec.type, value)
    Map.put(meta, key, merge_value(key, spec, default(meta, key), Map.fetch!(meta, key), value))
  end

  @doc "Adds `members` (one or a list) to the set fact `key`."
  @spec add(struct(), table(), atom(), atom() | [atom()]) :: struct()
  def add(meta, table, key, members) do
    case spec!(table, key) do
      %{merge: :union} -> put(meta, table, key, List.wrap(members))
      _other -> raise ArgumentError, "#{inspect(key)} is not a set fact"
    end
  end

  @doc "The facts of `right` merged into `left` by their rules."
  @spec merge(struct(), struct(), table()) :: struct()
  def merge(left, right, table) do
    Enum.reduce(table, left, fn {key, spec}, acc ->
      value = Map.fetch!(right, key)

      if value == default(right, key),
        do: acc,
        else:
          Map.put(
            acc,
            key,
            merge_value(key, spec, default(acc, key), Map.fetch!(acc, key), value)
          )
    end)
  end

  @doc """
  The persisted facts that are set, string-keyed and JSON-ready: atoms as
  strings, a set as a list of strings, a map fact with string keys. `%{}`
  when none is.
  """
  @spec facts(struct(), table()) :: %{String.t() => term()}
  def facts(meta, table) do
    for {key, %{persist: true}} <- table,
        value = Map.fetch!(meta, key),
        value != default(meta, key),
        into: %{},
        do: {Atom.to_string(key), to_json(value)}
  end

  @doc """
  A fact of a struct, or of a persisted map (string keys, as `facts/2`
  wrote it and the database returns it), with its atoms back: the
  default when the map does not hold it.
  """
  @spec get(struct() | map() | nil, module(), table(), atom()) :: term()
  def get(%{__struct__: module} = meta, module, table, key) do
    spec!(table, key)
    Map.fetch!(meta, key)
  end

  def get(map, module, table, key) when is_map(map) do
    spec = spec!(table, key)

    case Map.fetch(map, Atom.to_string(key)) do
      {:ok, value} when value != nil -> from_json(spec.type, value)
      _absent -> Map.fetch!(struct(module), key)
    end
  end

  def get(nil, module, table, key) do
    spec!(table, key)
    Map.fetch!(struct(module), key)
  end

  # ── internals ──────────────────────────────────────────────────────────

  defp spec!(table, key) do
    case Map.fetch(table, key) do
      {:ok, spec} -> spec
      :error -> raise ArgumentError, "#{inspect(key)} is not a declared fact"
    end
  end

  defp default(%{__struct__: module}, key), do: Map.fetch!(struct(module), key)

  defp merge_value(_key, %{merge: :union}, _default, current, value),
    do: Enum.uniq(current ++ List.wrap(value))

  defp merge_value(_key, %{merge: :or}, _default, current, value), do: current or value

  defp merge_value(_key, %{merge: :sum}, _default, current, value),
    do: (current || 0) + (value || 0)

  defp merge_value(_key, %{merge: :last}, _default, _current, value), do: value

  defp merge_value(key, %{merge: :once}, default, current, value) do
    cond do
      current == default ->
        value

      value == default or value == current ->
        current

      true ->
        raise ArgumentError,
              "#{inspect(key)} is set once: #{inspect(current)}, then #{inspect(value)}"
    end
  end

  defp check!(key, type, value) do
    if valid?(type, value),
      do: :ok,
      else: raise(ArgumentError, "#{inspect(key)} does not take #{inspect(value, limit: 5)}")
  end

  defp valid?(_type, nil), do: true
  defp valid?(:boolean, value), do: is_boolean(value)
  defp valid?(:integer, value), do: is_integer(value)
  defp valid?(:atom, value), do: is_atom(value)
  defp valid?(:binary, value), do: is_binary(value)
  defp valid?(:uuid, value), do: is_binary(value)
  defp valid?(:datetime, value), do: match?(%DateTime{}, value)
  defp valid?({:enum, values}, value), do: value in values

  defp valid?({:set, members}, value),
    do: is_list(value) and Enum.all?(value, &(&1 in members))

  defp valid?({:map, keys}, value),
    do: is_map(value) and Enum.sort(Map.keys(value)) == Enum.sort(keys)

  defp to_json(value) when is_list(value), do: Enum.map(value, &to_json/1)
  defp to_json(%DateTime{} = value), do: DateTime.to_iso8601(value)

  defp to_json(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), to_json(item)} end)

  defp to_json(value) when is_boolean(value) or is_nil(value), do: value
  defp to_json(value) when is_atom(value), do: Atom.to_string(value)
  defp to_json(value), do: value

  defp from_json({:set, members}, values) when is_list(values),
    do: for(value <- values, member = member(members, value), member != nil, do: member)

  defp from_json({:enum, values}, value), do: member(values, value)
  defp from_json(:atom, value) when is_binary(value), do: existing_atom(value)

  defp from_json({:map, keys}, value) when is_map(value),
    do: Map.new(keys, &{&1, Map.get(value, Atom.to_string(&1), Map.get(value, &1))})

  defp from_json(_type, value), do: value

  # The vocabulary's own atom for a stored string, nil for one it does not
  # declare (a row written by a later version).
  defp member(members, value) do
    Enum.find(members, &(&1 == value or to_string(&1) == value))
  end

  # An atom fact read back: the atom when this version knows it, the
  # string as stored otherwise (a row a later version wrote).
  defp existing_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> value
  end
end
