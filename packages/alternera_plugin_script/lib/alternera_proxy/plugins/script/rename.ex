defmodule AlterneraProxy.Plugins.Script.Rename do
  @moduledoc """
  A script's text with a name it reads pointing at a new one
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.rename/4`):

    * `:step`: `steps.<id>` and `steps["<id>"]` (an id that is no Lua name is
      written indexed);
    * `:input`, `:context`: `input.<name>`, `context.<name>` and their
      indexed forms;
    * `:var`: `vars.<name>` and `vars["<name>"]`;
    * `:store`: the literal first argument of `store.get`, `store.list`,
      `store.put` and `store.update`;
    * `:pipeline`: the literal pipeline name `pipeline.call` is given.

  Only code is rewritten: a match that starts in a string or a comment is
  left as it is. The answer is `:unknown`, and the script is left to the
  person, when the rewrite cannot be shown to move exactly the reads:

    * the script does not parse, or declares a variable of the table's name
      itself (`local steps`, a parameter, a loop variable), so that some
      `steps.<id>` may be its own and not the global;
    * for a step, it reaches `steps` by a computed name (`steps_unknown`);
    * the new name cannot be written where the old one stood;
    * read again after the rewrite, the script reads something else than
      what it read before with the old name turned into the new: for steps,
      inputs and context `Script.Reads.analyse/1`, for variables the same
      reading `Pipelines.VarRefs` makes (outside comments), for stores
      `Script.Reads.store_names/1`. A read the patterns missed (a long
      string as the key, a name split over lines) fails this check.
  """

  alias AlterneraProxy.Plugins.Script.Reads

  @lua_name ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  @store_name ~r/^[A-Za-z0-9_.-]{1,64}$/
  @tables %{
    step: "steps",
    input: "input",
    context: "context",
    var: "vars",
    store: "store",
    pipeline: "pipeline"
  }

  @doc "`source` with `old` of `kind` renamed to `new`: `{:ok, source}` or `:unknown`."
  @spec rename(String.t(), atom(), String.t(), String.t()) :: {:ok, String.t()} | :unknown
  def rename(source, _kind, same, same) when is_binary(source), do: {:ok, source}

  def rename(source, kind, old, new)
      when is_binary(source) and is_binary(old) and is_binary(new) do
    with {:ok, table} <- Map.fetch(@tables, kind),
         true <- writable?(kind, new),
         {:parsed, {:ok, chunk}} <- Reads.parsed(source),
         false <- table in declared(chunk),
         true <- followable?(kind, source),
         renamed = rewrite(source, kind, table, old, new),
         true <- same_reads?(kind, source, renamed, old, new) do
      {:ok, renamed}
    else
      _unknown -> :unknown
    end
  end

  def rename(_source, _kind, _old, _new), do: :unknown

  @doc """
  `source` with a key of a keyed step output renamed:
  `{:step_output, id, output}` for what the script reads of another step
  (`steps.<id>.<output>.<old>`, either part written indexed), `{:own_output,
  "outputs"}` for the step's own `outputs` table (`outputs.<old>` and
  `outputs["<old>"]`, set or read). `:unknown` as `rename/4`, and also
  when the script already names the new key there (the two would merge).
  """
  @spec rename_key(String.t(), tuple(), String.t(), String.t()) :: {:ok, String.t()} | :unknown
  def rename_key(source, _kind, same, same) when is_binary(source), do: {:ok, source}

  def rename_key(source, {:step_output, id, output}, old, new)
      when is_binary(source) and is_binary(id) and is_binary(output) and is_binary(old) and
             is_binary(new) do
    with true <- writable?(:step_output, new),
         {:parsed, {:ok, chunk}} <- Reads.parsed(source),
         false <- "steps" in declared(chunk),
         true <- followable?(:step, source),
         [] <- in_code(source, whole_output(source, id, output)),
         [] <- in_code(source, key_matches(source, id, output, new)),
         found = in_code(source, key_matches(source, id, output, old)),
         renamed = replace(source, found, new),
         [] <- in_code(renamed, key_matches(renamed, id, output, old)),
         true <- length(in_code(renamed, key_matches(renamed, id, output, new))) == length(found),
         true <- Reads.analyse(renamed) == Reads.analyse(source) do
      {:ok, renamed}
    else
      _unknown -> :unknown
    end
  end

  def rename_key(source, {:own_output, "outputs"}, old, new)
      when is_binary(source) and is_binary(old) and is_binary(new) do
    with true <- writable?(:own_output, new),
         {:parsed, {:ok, chunk}} <- Reads.parsed(source),
         false <- "outputs" in declared(chunk),
         found = in_code(source, matches(source, :own_output, "outputs", old)),
         [] <-
           if(found == [],
             do: [],
             else: in_code(source, matches(source, :own_output, "outputs", new))
           ),
         renamed = rewrite(source, :own_output, "outputs", old, new),
         true <-
           Reads.output_names(renamed) ==
             source |> Reads.output_names() |> Enum.map(&if(&1 == old, do: new, else: &1)),
         true <- Reads.analyse(renamed) == Reads.analyse(source) do
      {:ok, renamed}
    else
      _unknown -> :unknown
    end
  end

  def rename_key(_source, _kind, _old, _new), do: :unknown

  # `steps.<id>.<output>.<key>` with either of the three written indexed:
  # `{start, length, form, anchor}` of the key's part, `form` `:dot` or
  # `:index`, the anchor where `steps` begins.
  defp key_matches(source, id, output, key) do
    step = name_part(id)
    out = name_part(output)

    regex =
      ~r/(?<![\w.:])steps\s*(?:#{step})\s*(?:#{out})\s*(\.\s*#{Regex.escape(key)}(?![A-Za-z0-9_])|\[\s*["']#{Regex.escape(key)}["']\s*\])/

    for [{start, _length}, {at, length}] <- Regex.scan(regex, source, return: :index) do
      form = if binary_part(source, at, 1) == ".", do: :dot, else: :index
      {at, length, form, start}
    end
  end

  # `steps.<id>.<output>` not followed by a key: the output taken whole
  # (`local o = steps.calc.outputs`), whose keys the patterns cannot follow.
  defp whole_output(source, id, output) do
    regex =
      ~r/(?<![\w.:])steps\s*(?:#{name_part(id)})\s*(?:#{name_part(output)})(?!\s*(?:\.\s*[A-Za-z_]|\[))/

    for [{start, length}] <- Regex.scan(regex, source, return: :index),
        do: {start, length, :whole, start}
  end

  # A name after a table: `.name` (when it is a Lua name) or `["name"]`.
  defp name_part(name) do
    quoted = Regex.escape(name)
    indexed = "\\[\\s*[\"']#{quoted}[\"']\\s*\\]"

    if Regex.match?(@lua_name, name),
      do: "\\.\\s*#{quoted}(?![A-Za-z0-9_])|#{indexed}",
      else: indexed
  end

  defp in_code(source, matches) do
    skipped = not_code(source)
    Enum.reject(matches, fn {_start, _length, _form, anchor} -> inside?(skipped, anchor) end)
  end

  # The key's part of each match written with the new key.
  defp replace(source, matches, new) do
    matches
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.reduce(source, fn {start, length, form, _anchor}, acc ->
      <<before::binary-size(^start), _match::binary-size(^length), rest::binary>> = acc

      key =
        if form == :dot and Regex.match?(@lua_name, new), do: ".#{new}", else: ~s|["#{new}"]|

      before <> key <> rest
    end)
  end

  # A new name a Lua string holds as it is, or a store name.
  defp writable?(:store, new), do: Regex.match?(@store_name, new)
  defp writable?(_kind, new), do: new != "" and not String.contains?(new, ["\"", "\\", "\n"])

  defp followable?(:step, source), do: not Map.has_key?(Reads.analyse(source), :steps_unknown)
  defp followable?(_kind, _source), do: true

  # -- the rewrite ------------------------------------------------------------------

  defp rewrite(source, kind, table, old, new) do
    skipped = not_code(source)

    source
    |> matches(kind, table, old)
    |> Enum.reject(fn {_start, _length, _form, anchor} -> inside?(skipped, anchor) end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.reduce(source, fn {start, length, form, _anchor}, acc ->
      <<before::binary-size(^start), _match::binary-size(^length), rest::binary>> = acc
      before <> written(form, table, new) <> rest
    end)
  end

  # Each match as `{start, length, form, anchor}`, byte offsets into
  # `source`: what is replaced, and where the read begins (in code).
  defp matches(source, :store, _table, old) do
    regex = ~r/\bstore\s*\.\s*(?:get|list|put|update)\s*\(\s*(["'])#{Regex.escape(old)}\1/

    for [{start, length}, {quote_at, 1}] <- Regex.scan(regex, source, return: :index) do
      # Only the quoted name is rewritten.
      {quote_at, start + length - quote_at, {:store, binary_part(source, quote_at, 1)}, start}
    end
  end

  defp matches(source, :pipeline, _table, old) do
    regex = ~r/\bpipeline\s*\.\s*call\s*[(,]\s*(["'])#{Regex.escape(old)}\1/

    for [{start, length}, {quote_at, 1}] <- Regex.scan(regex, source, return: :index) do
      {quote_at, start + length - quote_at, {:store, binary_part(source, quote_at, 1)}, start}
    end
  end

  defp matches(source, _kind, table, old) do
    quoted = Regex.escape(old)
    indexed = ~r/(?<![\w.:])#{table}\s*\[\s*(["'])#{quoted}\1\s*\]/

    dotted =
      if Regex.match?(@lua_name, old),
        do: [{~r/(?<![\w.:])#{table}\s*\.\s*#{quoted}(?![A-Za-z0-9_])/, :dot}],
        else: []

    for {regex, form} <- [{indexed, :index} | dotted],
        [{start, length} | _groups] <- Regex.scan(regex, source, return: :index),
        do: {start, length, form, start}
  end

  defp written({:store, quote}, _table, new), do: quote <> new <> quote

  defp written(:dot, table, new) do
    if Regex.match?(@lua_name, new), do: "#{table}.#{new}", else: ~s|#{table}["#{new}"]|
  end

  defp written(:index, table, new), do: ~s|#{table}["#{new}"]|

  # -- reading it again -----------------------------------------------------------------

  defp same_reads?(kind, source, renamed, old, new) when kind in [:step, :input, :context] do
    before = Reads.analyse(source)
    later = Reads.analyse(renamed)
    prefix = Map.fetch!(%{step: "steps.", input: "input.", context: "context."}, kind)

    expected = before.fields |> Enum.map(&renamed_field(&1, prefix, old, new)) |> Enum.uniq()

    Enum.sort(expected) == Enum.sort(later.fields) and before.unknown == later.unknown and
      Map.has_key?(before, :steps_unknown) == Map.has_key?(later, :steps_unknown)
  end

  defp same_reads?(:var, source, renamed, old, new),
    do: var_reads(renamed) == Enum.map(var_reads(source), &if(&1 == old, do: new, else: &1))

  defp same_reads?(:store, source, renamed, old, new) do
    {reads, writes} = Reads.store_names(source)
    rename = fn names -> Enum.map(names, &if(&1 == old, do: new, else: &1)) end
    Reads.store_names(renamed) == {rename.(reads), rename.(writes)}
  end

  defp same_reads?(:pipeline, source, renamed, old, new) do
    Reads.call_targets(renamed) ==
      source |> Reads.call_targets() |> Enum.map(&if(&1 == old, do: new, else: &1)) |> Enum.uniq()
  end

  # `steps.<old>` and `steps.<old>.<output>` with the new name.
  defp renamed_field(field, prefix, old, new) do
    cond do
      field == prefix <> old ->
        prefix <> new

      String.starts_with?(field, prefix <> old <> ".") ->
        String.replace_prefix(field, prefix <> old, prefix <> new)

      true ->
        field
    end
  end

  # What `Pipelines.VarRefs` reads of a script: `vars.<name>` and
  # `vars["<name>"]` outside comments, in order.
  defp var_reads(source) do
    skipped = comments(source)

    [
      {~r/\bvars\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)/, 1},
      {~r/\bvars\s*\[\s*(["'])(.+?)\1\s*\]/, 2}
    ]
    |> Enum.flat_map(fn {regex, group} ->
      for match <- Regex.scan(regex, source, return: :index),
          {start, _length} = hd(match),
          not inside?(skipped, start),
          {at, length} = Enum.at(match, group),
          do: {start, binary_part(source, at, length)}
    end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  # -- what is not code ---------------------------------------------------------------------

  # The byte ranges of `source` that are strings or comments, `{start, stop}`.
  defp not_code(source), do: for({start, stop, _kind} <- regions(source), do: {start, stop})

  defp comments(source), do: for({start, stop, :comment} <- regions(source), do: {start, stop})

  # Strings (quoted and long) and comments (to the end of the line, and
  # long), `{start, stop, kind}` in order: a `--` inside a string is no
  # comment, and a quote inside a comment opens no string.
  defp regions(source), do: source |> scan_regions(0, []) |> Enum.reverse()

  defp scan_regions(<<>>, _at, acc), do: acc

  defp scan_regions(<<"--", rest::binary>> = text, at, acc) do
    length =
      case Regex.run(~r/\A\[(=*)\[/, rest) do
        [open, level] -> 2 + byte_size(open) + through(drop(rest, open), "]" <> level <> "]")
        nil -> 2 + upto(rest, "\n")
      end

    region(text, at, length, :comment, acc)
  end

  defp scan_regions(<<"[", rest::binary>> = text, at, acc) do
    case Regex.run(~r/\A(=*)\[/, rest) do
      [open, level] ->
        length = 1 + byte_size(open) + through(drop(rest, open), "]" <> level <> "]")
        region(text, at, length, :string, acc)

      nil ->
        scan_regions(rest, at + 1, acc)
    end
  end

  defp scan_regions(<<quote, rest::binary>> = text, at, acc) when quote in [?", ?'] do
    region(text, at, 1 + quoted_length(rest, quote, 0), :string, acc)
  end

  defp scan_regions(<<_byte, rest::binary>>, at, acc), do: scan_regions(rest, at + 1, acc)

  defp region(text, at, length, kind, acc) do
    length = min(length, byte_size(text))
    <<_region::binary-size(^length), rest::binary>> = text
    scan_regions(rest, at + length, [{at, at + length, kind} | acc])
  end

  defp drop(text, prefix),
    do: binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix))

  # The bytes of `text` through the first `close`, or all of it.
  defp through(text, close) do
    case :binary.match(text, close) do
      {found, length} -> found + length
      :nomatch -> byte_size(text)
    end
  end

  defp upto(text, char) do
    case :binary.match(text, char) do
      {found, _length} -> found
      :nomatch -> byte_size(text)
    end
  end

  # The bytes of a quoted string after its opening quote, through its
  # closing one; an unclosed string ends at the line.
  defp quoted_length(<<>>, _quote, n), do: n

  defp quoted_length(<<?\\, _char, rest::binary>>, quote, n),
    do: quoted_length(rest, quote, n + 2)

  defp quoted_length(<<quote, _rest::binary>>, quote, n), do: n + 1
  defp quoted_length(<<?\n, _rest::binary>>, _quote, n), do: n
  defp quoted_length(<<_byte, rest::binary>>, quote, n), do: quoted_length(rest, quote, n + 1)

  defp inside?(spans, offset),
    do: Enum.any?(spans, fn {start, stop} -> offset >= start and offset < stop end)

  # -- names the script declares itself ---------------------------------------------------------

  # Every name a `local`, a function parameter or a loop variable declares,
  # anywhere in the chunk.
  defp declared(chunk), do: chunk |> collect_declared([]) |> MapSet.new()

  defp collect_declared({:local, _line, {:assign, _l, names, values}}, acc),
    do: collect_declared(values, names(names) ++ acc)

  defp collect_declared({:local, _line, {:functiondef, _l, name, params, body}}, acc),
    do: collect_declared(body, names([name | params]) ++ acc)

  defp collect_declared({:functiondef, _line, params, body}, acc),
    do: collect_declared(body, names(params) ++ acc)

  defp collect_declared({:functiondef, _line, _name, params, body}, acc),
    do: collect_declared(body, names(params) ++ acc)

  defp collect_declared({:for, _line, {:NAME, _l, _n} = var, from, to, body}, acc),
    do: collect_declared([from, to, body], names([var]) ++ acc)

  defp collect_declared({:for, _line, {:NAME, _l, _n} = var, from, to, step, body}, acc),
    do: collect_declared([from, to, step, body], names([var]) ++ acc)

  defp collect_declared({:for, _line, names, values, body}, acc) when is_list(names),
    do: collect_declared([values, body], names(names) ++ acc)

  defp collect_declared(node, acc) when is_tuple(node),
    do: node |> Tuple.to_list() |> collect_declared(acc)

  defp collect_declared(nodes, acc) when is_list(nodes),
    do: Enum.reduce(nodes, acc, &collect_declared/2)

  defp collect_declared(_leaf, acc), do: acc

  defp names(list) do
    Enum.flat_map(list, fn
      {:NAME, _line, name} -> [name]
      {{:NAME, _line, name}, _attribute} -> [name]
      _other -> []
    end)
  end
end
