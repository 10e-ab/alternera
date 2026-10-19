defmodule ReactiveProxy.Pipelines.WrapperUpgrade do
  @moduledoc """
  Brings a pipeline written before spec 059 Q10 to the wrapper
  parameters: a wrapper's expected values (`expects`) become its
  parameters of kind `wrapper`, and the `provided` location they were
  written to and read from becomes `wrapper` (written) and `input`
  (read). The import uses it for an export made before Q10; the
  migration `PipelineWrapperParameters` holds its own copy of the same
  rules for the stored pipelines.

  `upgrade/1` takes a pipeline map with string keys (an export's, a
  stored row's) and returns it upgraded:

    * each `expects` entry is appended to `parameters` with
      `"kind" => "wrapper"`, and `expects` is dropped;
    * a To row's `to` or a step's `target` `{"in": "provided", "name": n}`
      becomes `{"in": "wrapper", "name": n}` (written whole, no path);
    * any other `{"in": "provided", …}` (a read) becomes `{"in": "input",
      …}`, and a `provided` condition an `input` condition;
    * `${provided.` in a template becomes `${input.`;
    * Lua's global `provided` in a Script step's `source` becomes `input`
      (`rename_lua_global/3`).
  """

  @sections ~w(before implementation after on_error)

  @doc "`pipeline` (string keys) upgraded; see the module doc."
  @spec upgrade(map()) :: map()
  def upgrade(%{} = pipeline) do
    {expects, pipeline} = Map.pop(pipeline, "expects")
    wrapper = for %{} = entry <- List.wrap(expects), do: Map.put(entry, "kind", "wrapper")

    pipeline =
      Enum.reduce(@sections, pipeline, fn section, acc ->
        if Map.has_key?(acc, section),
          do: Map.update!(acc, section, &rewrite/1),
          else: acc
      end)

    if wrapper == [],
      do: pipeline,
      else: Map.put(pipeline, "parameters", List.wrap(pipeline["parameters"]) ++ wrapper)
  end

  # A Script step's Lua source is renamed as Lua, and left out of the
  # template rewrite; no other node's text is Lua.
  defp rewrite(%{"plugin" => "script", "settings" => %{"source" => source} = settings} = step)
       when is_binary(source) do
    step
    |> Map.put("settings", Map.delete(settings, "source"))
    |> rewrite()
    |> put_in(["settings", "source"], rename_lua_global(source, "provided", "input"))
  end

  defp rewrite(%{} = map) do
    map
    |> Map.new(fn
      {key, %{"in" => "provided"} = location} when key in ["to", "target"] ->
        {key, location |> Map.put("in", "wrapper") |> Map.delete("path")}

      {key, value} ->
        {key, rewrite(value)}
    end)
    |> read()
  end

  defp rewrite(list) when is_list(list), do: Enum.map(list, &rewrite/1)
  defp rewrite(text) when is_binary(text), do: String.replace(text, "${provided.", "${input.")
  defp rewrite(other), do: other

  defp read(%{"in" => "provided"} = map), do: Map.put(map, "in", "input")
  defp read(%{"type" => "provided", "name" => _name} = map), do: Map.put(map, "type", "input")
  defp read(map), do: map

  @doc """
  Whether Lua `source` reads the global `name`, indexed (`name.x`) or
  bare (`f(name)`): not as a field, a table's key, in a string or a
  comment, nor when the script declares or assigns its own `name`.
  """
  @spec uses_lua_global?(String.t() | nil, String.t()) :: boolean()
  def uses_lua_global?(source, name) when is_binary(source),
    do: String.contains?(source, name) and mentions_global?(source, name)

  def uses_lua_global?(_source, _name), do: false

  @doc """
  `source` (Lua) with the global `from` renamed `to` where it is indexed
  (`from.x`, `from["x"]`): not inside a string or a comment, not a field
  (`t.from.x`), and not at all when the script declares or assigns a
  `from` of its own (`local from`, `function from`, `from = …`), which
  is then its own value and is left as it is.
  """
  @spec rename_lua_global(String.t(), String.t(), String.t()) :: String.t()
  def rename_lua_global(source, from, to) do
    list = scan(source, [])
    tokens = List.to_tuple(list)

    if declares?(list, tokens, from) do
      source
    else
      list
      |> Enum.with_index()
      |> Enum.map_join(fn {token, index} -> render(token, index, tokens, from, to) end)
    end
  end

  defp render({:ident, name}, index, tokens, name, to) do
    if indexed?(tokens, index) and not field?(tokens, index), do: to, else: name
  end

  defp render({_kind, text}, _index, _tokens, _from, _to), do: text

  # `from` followed by `.` or `[` (spaces between allowed).
  defp indexed?(tokens, index) do
    case next_code(tokens, index + 1, 1) do
      {:other, "." <> rest} -> not String.starts_with?(rest, ".")
      {:other, "[" <> _rest} -> true
      _other -> false
    end
  end

  # `t.from` or `t:from`: a field, not the global.
  defp field?(tokens, index) do
    case next_code(tokens, index - 1, -1) do
      {:other, text} ->
        (String.ends_with?(text, ".") and not String.ends_with?(text, "..")) or
          String.ends_with?(text, ":")

      _other ->
        false
    end
  end

  defp declares?(list, tokens, from) do
    list
    |> Enum.zip(brace_depths(list))
    |> Enum.with_index()
    |> Enum.any?(fn
      {{{:ident, ^from}, depth}, index} ->
        case {next_code(tokens, index - 1, -1), next_code(tokens, index + 1, 1)} do
          {{:ident, keyword}, _next} when keyword in ["local", "function"] ->
            true

          # `from = …` assigns it; inside `{…}` it is a table's key.
          {_previous, {:other, "=" <> rest}} ->
            depth == 0 and not String.starts_with?(rest, "=")

          _other ->
            false
        end

      _token ->
        false
    end)
  end

  # How many table constructors (`{…}`) each token stands in.
  defp brace_depths(list) do
    {depths, _depth} =
      Enum.map_reduce(list, 0, fn
        {:other, text}, depth ->
          opened = depth + count(text, "{") - count(text, "}")
          {depth, max(opened, 0)}

        _token, depth ->
          {depth, depth}
      end)

    depths
  end

  defp count(text, char), do: length(:binary.matches(text, char))

  # The nearest token from `index` in `step` direction that is not space,
  # a string or a comment, with the text trimmed.
  defp next_code(tokens, index, _step) when index < 0 or index >= tuple_size(tokens), do: nil

  defp next_code(tokens, index, step) do
    case elem(tokens, index) do
      {:space, _text} ->
        next_code(tokens, index + step, step)

      {:other, text} ->
        trimmed = if step > 0, do: String.trim_leading(text), else: String.trim_trailing(text)
        if trimmed == "", do: next_code(tokens, index + step, step), else: {:other, trimmed}

      token ->
        token
    end
  end

  # Whether `source` reads the global `name` at all: indexed (`name.x`) or
  # bare (`f(name)`), never as a field (`t.name`), a table's key
  # (`{name = 1}`), in a string or a comment, or when the script declares
  # or assigns its own.
  defp mentions_global?(source, name) do
    list = scan(source, [])
    tokens = List.to_tuple(list)

    not declares?(list, tokens, name) and
      list
      |> Enum.zip(brace_depths(list))
      |> Enum.with_index()
      |> Enum.any?(fn
        {{{:ident, ^name}, depth}, index} ->
          not field?(tokens, index) and not key?(tokens, index, depth)

        _token ->
          false
      end)
  end

  defp key?(tokens, index, depth) do
    case next_code(tokens, index + 1, 1) do
      {:other, "=" <> rest} -> depth > 0 and not String.starts_with?(rest, "=")
      _other -> false
    end
  end

  # -- a scanner just good enough to tell code from strings and comments ---

  defp scan(<<>>, acc), do: Enum.reverse(acc)

  defp scan("--" <> rest = text, acc) do
    case long_open(rest) do
      {:ok, close} -> skip_to(text, 2 + byte_size(open_of(rest)), close, :comment, acc)
      :error -> line_comment(text, acc)
    end
  end

  defp scan(<<quote, _rest::binary>> = text, acc) when quote in [?", ?'],
    do: short_string(text, quote, acc)

  defp scan("[" <> rest = text, acc) do
    case long_open("[" <> rest) do
      {:ok, close} -> skip_to(text, byte_size(open_of("[" <> rest)), close, :string, acc)
      :error -> scan(rest, push_other(acc, "["))
    end
  end

  defp scan(<<char, _rest::binary>> = text, acc)
       when char in ?a..?z or char in ?A..?Z or char == ?_ do
    [ident] = Regex.run(~r/\A[A-Za-z_][A-Za-z0-9_]*/, text)

    scan(binary_part(text, byte_size(ident), byte_size(text) - byte_size(ident)), [
      {:ident, ident} | acc
    ])
  end

  defp scan(<<char, rest::binary>>, acc) when char in [?\s, ?\t, ?\n, ?\r],
    do: scan(rest, [{:space, <<char>>} | acc])

  defp scan(<<char::utf8, rest::binary>>, acc), do: scan(rest, push_other(acc, <<char::utf8>>))
  defp scan(<<byte, rest::binary>>, acc), do: scan(rest, push_other(acc, <<byte>>))

  defp push_other([{:other, text} | acc], more), do: [{:other, text <> more} | acc]
  defp push_other(acc, more), do: [{:other, more} | acc]

  # `[[` or `[=*[`: the closing bracket it needs.
  defp long_open(text) do
    case Regex.run(~r/\A\[(=*)\[/, text) do
      [_whole, equals] -> {:ok, "]" <> equals <> "]"}
      nil -> :error
    end
  end

  defp open_of(text), do: text |> then(&Regex.run(~r/\A\[=*\[/, &1)) |> hd()

  defp skip_to(text, from, close, kind, acc) do
    rest = binary_part(text, from, byte_size(text) - from)

    case :binary.match(rest, close) do
      {at, length} ->
        size = from + at + length

        scan(binary_part(text, size, byte_size(text) - size), [
          {kind, binary_part(text, 0, size)} | acc
        ])

      :nomatch ->
        Enum.reverse([{kind, text} | acc])
    end
  end

  defp line_comment(text, acc) do
    case :binary.match(text, "\n") do
      {at, _length} ->
        scan(binary_part(text, at, byte_size(text) - at), [
          {:comment, binary_part(text, 0, at)} | acc
        ])

      :nomatch ->
        Enum.reverse([{:comment, text} | acc])
    end
  end

  defp short_string(<<quote, rest::binary>>, quote, acc),
    do: string_body(rest, quote, <<quote>>, acc)

  defp string_body(<<>>, _quote, seen, acc), do: Enum.reverse([{:string, seen} | acc])

  defp string_body(<<?\\, char, rest::binary>>, quote, seen, acc),
    do: string_body(rest, quote, seen <> <<?\\, char>>, acc)

  defp string_body(<<char, rest::binary>>, char, seen, acc),
    do: scan(rest, [{:string, seen <> <<char>>} | acc])

  defp string_body(<<?\n, _rest::binary>> = text, _quote, seen, acc),
    do: scan(text, [{:string, seen} | acc])

  defp string_body(<<char, rest::binary>>, quote, seen, acc),
    do: string_body(rest, quote, seen <> <<char>>, acc)
end
