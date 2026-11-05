defmodule AlterneraProxy.Pipelines.VarRefs do
  @moduledoc """
  The exchange variables a pipeline's steps read and write, found in their
  stored settings, so the editor can show what a pipeline expects the
  others to set (its contract, otherwise only in its scripts) and flag a
  name nothing sets.

    * Reads: `vars.<name>` and `vars["<name>"]` in a script's `source`
      (Lua, outside its comments), `${var.<name>}` (with or without a path
      after it) in any setting that takes a template (`HttpUtils`),
      a `{"in": "vars"}` location a step reads (any but a To row's `to` or
      a step's `target`) and a `var` condition. A name built at run time
      (`vars[k]`) is not found.
    * Writes: every location a step writes to that is a variable: a
      `target` or a To row's `to` of `%{"in" => "vars", "name" => name}`.

  Both walk the whole tree: steps in a Try, its catches, a Choice's
  branches and On error alike. The result is plain names, sorted; the key
  the values written to Outer pipeline parameters are held under
  (`Location.outer_key/0`) is never one.

  `step_reads/1` does the same for the outputs a pipeline's steps read of
  each other (`Plugin.StepOutputs`): `{"in": "steps"}` locations,
  `${steps.…}` templates and `step` conditions
  (`StepOutputs.settings_refs/1`), and a script's `steps` table
  (`Script.Reads`, `StepOutputs.script_refs/1`).
  """

  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.StepOutputs

  @lua_dot ~r/\bvars\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)/
  @lua_index ~r/\bvars\s*\[\s*(["'])(.+?)\1\s*\]/
  @template ~r/\$\{var\.([A-Za-z_][A-Za-z0-9_-]*)/

  @doc "The variable names `sections` (stored form, any nesting) read."
  @spec reads(term()) :: [String.t()]
  def reads(sections), do: sections |> sites() |> names(:read)

  @doc "The variable names `sections` (stored form, any nesting) write."
  @spec writes(term()) :: [String.t()]
  def writes(sections), do: sections |> sites() |> names(:write)

  @doc """
  Every place `term` (a pipeline's lists, or any stored term) reads or
  writes a variable (`Pipelines.Refs.Ref`, kind `:var`): a `:location`, a
  `var` `:condition`, a `:template` and a script's `:lua` read (`path` its
  settings), each with its section and node when `term` is a pipeline's
  lists. What `reads/1` and `writes/1` name.
  """
  @spec sites(term()) :: [Ref.t()]
  def sites(term) do
    index = Walk.index(term)

    for {path, value} <- Walk.values(term),
        {name, form, role, at} <- match(path, value),
        do: Refs.place(%Ref{kind: :var, name: name, path: at, form: form, role: role}, index)
  end

  @doc "The variable names the `${var.…}` templates in `text` read, in order."
  @spec text_names(String.t()) :: [String.t()]
  def text_names(text) when is_binary(text), do: scan(@template, text, 0)

  defp names(sites, role) do
    for(%Ref{role: ^role, name: name} <- sites, into: MapSet.new(), do: name)
    |> without_reserved()
    |> sorted()
  end

  # What the map or text at `path` names: `{name, form, role, path}`. A
  # script's source is Lua; any other text may hold a template.
  defp match(path, %{} = map) do
    lua =
      case get(map, :source) do
        source when is_binary(source) ->
          for name <- lua_reads(source), do: {name, :lua, :read, path}

        _none ->
          []
      end

    lua ++ location(path, map)
  end

  defp match(path, text) when is_binary(text),
    do: for(name <- text_names(text), do: {name, :template, :read, path})

  # A `{"in": "vars"}` location under a To row's `to` or a step's `target`
  # writes, any other reads, and so does a `var` condition. `to` and
  # `target` are the only keys a stored step writes a location under
  # (`Plugin.Targets`): a plugin that adds another must be added here, or
  # its writes count as reads and the save refuses them.
  defp location(path, location) do
    if List.last(path) in ["to", "target", :to, :target],
      do: write(path, location),
      else: read(path, location)
  end

  defp write(path, location) do
    for name <- var_name(location), do: {name, :location, :write, path}
  end

  defp read(path, %{"in" => "vars", "name" => name}) when is_binary(name),
    do: [{String.trim(name), :location, :read, path}]

  defp read(path, %{"type" => "var", "name" => name}) when is_binary(name),
    do: [{String.trim(name), :condition, :read, path}]

  defp read(_path, _map), do: []

  @doc """
  The step outputs `sections` (stored form, any nesting) read, as
  `%{reads: ["<id>.<output>", …], any?: boolean}`: sorted, `<id>` alone for
  a script that reads a step's whole table, and `any?` when a script
  reaches `steps` by a name it computes, which may be any step.
  """
  @spec step_reads(term()) :: %{reads: [String.t()], any?: boolean()}
  def step_reads(sections) do
    {pairs, any?} =
      collect(
        sections,
        &step_read_pairs/2,
        {MapSet.new(StepOutputs.settings_refs(sections)), false}
      )

    reads =
      pairs
      |> Enum.map(fn
        {id, nil} -> id
        {id, output} -> "#{id}.#{output}"
      end)
      |> Enum.uniq()
      |> Enum.sort()

    %{reads: reads, any?: any?}
  end

  defp step_read_pairs(%{} = map, {pairs, any?}) do
    case map |> StepAnalysis.reads() |> StepOutputs.script_refs() do
      {:ok, found} -> {Enum.reduce(found, pairs, &MapSet.put(&2, &1)), any?}
      :unknown -> {pairs, true}
    end
  end

  defp step_read_pairs(_text, acc), do: acc

  # -- the walk -------------------------------------------------------------------

  defp collect(%_{} = _struct, _fun, acc), do: acc

  defp collect(%{} = map, fun, acc) do
    acc = fun.(map, acc)
    Enum.reduce(map, acc, fn {_key, value}, acc -> collect(value, fun, acc) end)
  end

  defp collect(list, fun, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect(&1, fun, &2))

  defp collect(text, fun, acc) when is_binary(text), do: fun.(text, acc)
  defp collect(_other, _fun, acc), do: acc

  defp lua_reads(source) do
    code = without_comments(source)
    scan(@lua_dot, code, 0) ++ scan(@lua_index, code, 1)
  end

  # A Lua source without its comments (`-- …` to the end of the line, and
  # `--[[ … ]]` with any number of `=`), so a variable a comment names is
  # no read. Strings, quoted and long (`[[ … ]]`), are kept whole: a `--`
  # inside one is no comment.
  defp without_comments(source), do: strip(source, []) |> IO.iodata_to_binary()

  defp strip(<<>>, acc), do: Enum.reverse(acc)

  defp strip(<<"--", rest::binary>>, acc) do
    case Regex.run(~r/\A\[(=*)\[/, rest) do
      [open, level] ->
        close = "]" <> level <> "]"

        case :binary.split(
               binary_part(rest, byte_size(open), byte_size(rest) - byte_size(open)),
               close
             ) do
          [_comment, after_comment] -> strip(after_comment, [" " | acc])
          [_unclosed] -> Enum.reverse(acc)
        end

      nil ->
        case :binary.split(rest, "\n") do
          [_comment, after_comment] -> strip(after_comment, ["\n" | acc])
          [_last] -> Enum.reverse(acc)
        end
    end
  end

  # A long string (`[[ … ]]`, `[=[ … ]=]`) is kept whole too: a `--` inside
  # one is no comment.
  defp strip(<<"[", rest::binary>> = text, acc) do
    case Regex.run(~r/\A(=*)\[/, rest) do
      [open, level] ->
        body = binary_part(rest, byte_size(open), byte_size(rest) - byte_size(open))

        case :binary.split(body, "]" <> level <> "]") do
          [string, after_string] ->
            strip(after_string, ["]#{level}]", string, "[#{open}" | acc])

          [_unclosed] ->
            Enum.reverse([text | acc])
        end

      nil ->
        strip(rest, ["[" | acc])
    end
  end

  defp strip(<<quote, rest::binary>>, acc) when quote in [?", ?'] do
    {string, rest} = take_string(rest, quote, [<<quote>>])
    strip(rest, [string | acc])
  end

  defp strip(<<char::utf8, rest::binary>>, acc), do: strip(rest, [<<char::utf8>> | acc])
  defp strip(<<byte, rest::binary>>, acc), do: strip(rest, [<<byte>> | acc])

  defp take_string(<<>>, _quote, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp take_string(<<?\\, char, rest::binary>>, quote, acc),
    do: take_string(rest, quote, [<<?\\, char>> | acc])

  defp take_string(<<quote, rest::binary>>, quote, acc),
    do: {[<<quote>> | acc] |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp take_string(<<byte, rest::binary>>, quote, acc),
    do: take_string(rest, quote, [<<byte>> | acc])

  defp scan(regex, text, index) do
    regex
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(&Enum.at(&1, index))
  end

  defp var_name(location) do
    case {to_string(get(location, :in)), get(location, :name)} do
      {"vars", name} when is_binary(name) and name != "" -> [name]
      _other -> []
    end
  end

  defp sorted(set), do: set |> MapSet.to_list() |> Enum.sort()

  # The key the values written to Outer pipeline parameters are held under in
  # the variables (`Location.outer_key/0`) is no variable a step reads
  # or writes.
  defp without_reserved(set), do: MapSet.delete(set, Location.outer_key())

  defp get(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
