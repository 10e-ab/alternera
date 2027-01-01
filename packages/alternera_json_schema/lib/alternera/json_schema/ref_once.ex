defmodule Alternera.JsonSchema.RefOnce do
  @moduledoc """
  Evaluates a `$ref` once per place in the value, for the schemas where
  that is the difference between linear and exponential time.

  `JSV` evaluates every branch of an `anyOf` or `oneOf`, also one whose
  tag has failed already. Where two branches lead back to the schema they
  are in (a tagged union of `and` and `or` nodes, say), each level of the
  value doubles the work: 300 ms for 357 bytes nested 16 deep. This module
  stands in for `JSV`'s `core` vocabulary, which holds `$ref`, and keeps
  the result of such a reference while one value is checked. A schema's
  result depends on the schema, the value and its place alone, unless a
  `$dynamicRef` reads the way taken there or a cast changes the value, so
  the answer and its errors are `JSV`'s own.

  Only references `repeated/1` names are kept: where a cycle of the schema
  branches (a schema on it refers twice or more to one that leads into a
  cycle), those on any cycle. Every other schema pays one process
  dictionary read per reference. And only results for an object or a list
  that holds another are kept: nothing below any other value can double
  the work, and a long list of numbers costs no memory.

  A place has a number. Hashing its path would make each of many values
  deep down, or under a long name, cost time with the depth or the name's
  length. So a kept reference leaves a mark with its place's number in the
  context's `data_path`, and a place further down is found from the nearest
  mark: by that number and the segments since, no more than the schema nests
  without a cycle. The marks are in the errors' paths as well; `path/1`
  takes them out.

  A kept failure is used wherever its reference is met again, and the errors
  hold it each time, so written out they would double with each level as the
  work did. It is therefore one entry of the errors, with a number
  (`t:failure/0`), and whoever lists them lists each number once.

  It reads fields of `JSV`'s validation context and of its built root, as
  they are in `JSV` 0.28.
  """

  use JSV.Vocabulary, priority: 100

  alias Alternera.JsonSchema.TimeLimit
  alias JSV.Validator
  alias JSV.Vocabulary.V202012.Core

  @kept {__MODULE__, :kept}

  @typedoc "A kept failure among `JSV`'s errors: its number and its own errors."
  @type failure :: {__MODULE__, pos_integer(), [term()]}

  @doc "The `:vocabularies` option of `JSV.build/2` that puts this module in."
  @spec vocabularies() :: %{String.t() => module()}
  def vocabularies do
    %{
      "https://json-schema.org/draft/2020-12/vocab/core" => __MODULE__,
      "https://json-schema.org/draft-07/--fallback--vocab/core" => __MODULE__.Draft7
    }
  end

  @doc """
  The references of a built schema whose results are worth keeping, for
  `run/2`: none for a schema with no branching cycle, with a dynamic
  reference or with a cast.
  """
  @spec repeated(JSV.Root.t()) :: MapSet.t()
  def repeated(%JSV.Root{has_casts: true}), do: MapSet.new()

  def repeated(%JSV.Root{validators: validators}) do
    edges = Map.new(validators, fn {key, validator} -> {key, refs(validator, [])} end)

    with false <- Enum.any?(edges, fn {_key, refs} -> Enum.any?(refs, &dynamic?/1) end),
         {cyclic, leading} = cycles(edges),
         true <- Enum.any?(cyclic, &(Enum.count(edges[&1], fn ref -> ref in leading end) > 1)) do
      cyclic
    else
      _nothing_to_keep -> MapSet.new()
    end
  end

  @doc "Runs `fun`, a `JSV.validate/2`, keeping the results of the `repeated` references."
  @spec run(MapSet.t(), (-> result)) :: result when result: term()
  def run(repeated, fun) do
    # A check inside another (from a format's module) has results of its own.
    around = Process.delete(@kept)

    if MapSet.size(repeated) > 0,
      do: Process.put(@kept, {repeated, %{places: %{:root => {0, %{}}}, last: {0, [], []}}})

    try do
      fun.()
    after
      if around, do: Process.put(@kept, around), else: Process.delete(@kept)
    end
  end

  @doc "An error's `data_path` without this module's marks."
  @spec path([term()]) :: [String.t() | integer()]
  def path(data_path), do: Enum.reject(data_path, &is_tuple/1)

  # ---- The reference graph ------------------------------------------------------

  # Every reference in a built schema, one that stands twice listed twice.
  defp refs({:ref, _eval_path, key}, acc), do: [key | acc]
  defp refs({:alias_of, key}, acc), do: [key | acc]
  defp refs(%Regex{}, acc), do: acc
  defp refs(%{__struct__: _} = struct, acc), do: struct |> Map.from_struct() |> refs(acc)
  defp refs(map, acc) when is_map(map), do: map |> Map.values() |> refs(acc)
  defp refs([head | tail], acc), do: refs(tail, refs(head, acc))
  defp refs(tuple, acc) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> refs(acc)
  defp refs(_other, acc), do: acc

  defp dynamic?({:dynamic_anchor, _ns, _anchor}), do: true
  defp dynamic?(_key), do: false

  # The schemas on a cycle of references, and those that lead to one.
  defp cycles(edges) do
    graph = :digraph.new()

    try do
      for {key, _refs} <- edges, do: :digraph.add_vertex(graph, key)
      for {key, refs} <- edges, ref <- refs, do: :digraph.add_edge(graph, key, ref)
      cyclic = graph |> :digraph_utils.cyclic_strong_components() |> Enum.concat()
      {MapSet.new(cyclic), MapSet.new(:digraph_utils.reaching(cyclic, graph))}
    after
      :digraph.delete(graph)
    end
  end

  # ---- The vocabulary -----------------------------------------------------------

  @impl true
  defdelegate init_validators(opts), to: Core

  @impl true
  defdelegate handle_keyword(pair, acc, builder, raw_schema), to: Core

  @impl true
  defdelegate finalize_validators(acc), to: Core

  # `Core` writes no error of its own.
  @impl true
  def format_error(kind, _args, _data), do: Atom.to_string(kind)

  @impl true
  def validate(data, validators, context) do
    TimeLimit.check!()

    case Process.get(@kept) do
      nil ->
        Core.validate(data, validators, context)

      {repeated, _state} ->
        nests? = nests?(data)

        Validator.reduce(validators, data, context, fn {:ref, eval_path, ref}, data, context ->
          if nests? and MapSet.member?(repeated, ref),
            do: once(data, ref, eval_path, context),
            else: Validator.validate_ref(data, ref, eval_path, context)
        end)
    end
  end

  defp nests?(list) when is_list(list), do: Enum.any?(list, &holds?/1)
  defp nests?(map) when is_map(map), do: map |> Map.values() |> Enum.any?(&holds?/1)
  defp nests?(_scalar), do: false

  defp holds?(value), do: is_map(value) or is_list(value)

  # What the result depends on beside the schema and the place: the
  # references already open there (one met again ends the cycle) and what
  # the schema around has evaluated of this value. `evaluated` holds a
  # frame for each level; only the first is this value's.
  defp once(data, ref, eval_path, context) do
    {repeated, state} = Process.get(@kept)
    {at, state} = at(context.data_path, state)
    {number, results, state} = place(at, state)

    open = Enum.sort(for {open, _data} <- context.seen_refs, do: open)
    asked = {ref, open, hd(context.evaluated)}

    case results do
      %{^asked => result} ->
        Process.put(@kept, {repeated, state})
        merged(result, data, context)

      _not_kept ->
        Process.put(@kept, {repeated, state})
        marked = mark(context.data_path, {number, at})

        result =
          case Validator.validate_ref(data, ref, eval_path, %{
                 context
                 | errors: [],
                   data_path: marked
               }) do
            {:ok, _data, after_ref} -> {:ok, hd(after_ref.evaluated)}
            {:error, after_ref} -> {:error, [failure(after_ref.errors)]}
          end

        # Read again: the references inside this one have been kept since.
        {repeated, state} = Process.get(@kept)
        {number, results} = Map.fetch!(state.places, at)
        places = Map.put(state.places, at, {number, Map.put(results, asked, result)})
        Process.put(@kept, {repeated, %{state | places: places}})
        merged(result, data, context)
    end
  end

  # Numbered for the process, not for the check: a check inside another
  # starts its own state, and its errors may end up in the other's.
  defp failure(errors), do: {__MODULE__, System.unique_integer([:positive]), errors}

  defp merged({:ok, evaluated}, data, context),
    do: {:ok, data, %{context | evaluated: [evaluated | tl(context.evaluated)]}}

  defp merged({:error, errors}, _data, %{errors: []} = context),
    do: {:error, %{context | errors: errors}}

  defp merged({:error, errors}, _data, context),
    do: {:error, %{context | errors: [context.errors, errors]}}

  # ---- Places ---------------------------------------------------------------------

  # The value itself is place 0. Any other place is known by the number of
  # the place that holds it and its name or index there.

  # A mark: the place's number and what it is known by.
  defp mark([{_number, _at} | _] = marked, _place), do: marked
  defp mark(data_path, place), do: [place | data_path]

  defp at(data_path, state) do
    case since_mark(data_path, []) do
      {{_number, at}, []} ->
        {at, state}

      {{number, _at}, segments} ->
        {above, [last]} = Enum.split(segments, -1)
        {number, state} = number(number, above, state)
        {{number, last}, state}
    end
  end

  defp since_mark([{_number, _at} = mark | _above], segments), do: {mark, segments}
  defp since_mark([segment | above], segments), do: since_mark(above, [segment | segments])
  defp since_mark([], segments), do: {{0, :root}, segments}

  # The number of the place `above` leads to from `number`. The way taken
  # last is kept, as the members of one list ask for the same one in turn,
  # and its names are hashed once.
  defp number(number, [], state), do: {number, state}

  defp number(from, above, %{last: {last_from, last_above, last_numbers}} = state) do
    known = if last_from == from, do: Enum.zip(last_above, last_numbers), else: []
    {numbers, state} = numbers(above, known, from, state)
    {List.last(numbers), %{state | last: {from, above, numbers}}}
  end

  defp numbers([], _known, _from, state), do: {[], state}

  defp numbers([segment | above], [{segment, number} | known], _from, state) do
    {numbers, state} = numbers(above, known, number, state)
    {[number | numbers], state}
  end

  defp numbers([segment | above], _known, from, state) do
    {number, _results, state} = place({from, segment}, state)
    {numbers, state} = numbers(above, [], number, state)
    {[number | numbers], state}
  end

  defp place(at, %{places: places} = state) do
    case places do
      %{^at => {number, results}} ->
        {number, results, state}

      _new ->
        number = map_size(places)
        {number, %{}, %{state | places: Map.put(places, at, {number, %{}})}}
    end
  end
end
