defmodule ReactiveProxy.Repo.Migrations.PipelineWrapperParameters do
  @moduledoc """
  Spec 059 Q10: a wrapper's expected values become its parameters of kind
  `wrapper`, read as `input`, and the location an inner pipeline writes
  them to, `provided`, becomes `wrapper`.

  `up` moves each pipeline's `expects` entries to the end of its
  `parameters` with `"kind" => "wrapper"`, then rewrites its sections:

    * a To row's `to` or a step's `target` `{"in": "provided", "name": n}`
      becomes `{"in": "wrapper", "name": n}` (written whole, no path);
    * any other `{"in": "provided", …}` (a read) becomes `{"in": "input",
      …}`, and a `provided` condition an `input` condition;
    * `${provided.` in a template becomes `${input.`;
    * Lua's global `provided`, where a script's `source` indexes it
      (`provided.<name>`, `provided[…]`), becomes `input`: not in a
      string, a comment or a field, and not in a script that declares or
      assigns a `provided` of its own.

  A name that was both a call parameter and an expected value is kept
  twice and logged as a warning: the next save refuses it until one is
  renamed. Then the `expects` column goes. The pipelines' collaborative editing
  drafts (`editing_drafts`, kind `pipeline`), which hold the same fields
  in a document the editor loads as it is, are converted the same way.
  `down` puts the column back with each pipeline's wrapper parameters
  and rewrites the other way, the reads only for the names that pipeline
  had as wrapper parameters, and the drafts with it. It is lossy: an
  expected value had no `default`, so a wrapper parameter's is dropped,
  and the `path` `up` dropped from a `provided` write (one a write never
  took) is not put back.

  Lua's `provided` is renamed only where a script indexes it; a script
  that used the bare global (`f(provided)`) keeps it and reads nil, as no
  `provided` global exists any more; the migration logs a warning naming
  the pipeline, and its next save refuses the script.
  """

  use Ecto.Migration

  require Logger

  @sections ~w(before implementation after on_error)

  def up do
    convert(repo(), :up)
    convert_drafts(repo(), :up)

    alter table(:pipelines) do
      remove :expects
    end
  end

  def down do
    alter table(:pipelines) do
      add :expects, {:array, :map}, null: false, default: []
    end

    flush()

    convert(repo(), :down)
    convert_drafts(repo(), :down)
  end

  defp convert_drafts(repo, direction) do
    %{rows: rows} =
      repo.query!("SELECT id, document_id, document FROM editing_drafts WHERE kind = 'pipeline'")

    Enum.each(rows, fn [id, document_id, document] ->
      converted = convert_document(document, direction)

      if converted != document do
        repo.query!("UPDATE editing_drafts SET document = $1 WHERE id = $2", [converted, id])
        Logger.info("Editing draft of pipeline #{document_id}: converted (#{direction})")
      end
    end)
  end

  defp convert_document(%{} = document, :up) do
    {expects, document} = Map.pop(document, "expects")
    wrapper = for %{} = entry <- List.wrap(expects), do: Map.put(entry, "kind", "wrapper")
    document = rewrite(document, :up, nil)

    if wrapper == [],
      do: document,
      else: Map.put(document, "parameters", List.wrap(document["parameters"]) ++ wrapper)
  end

  defp convert_document(%{} = document, :down) do
    {wrapper, calls} =
      Enum.split_with(List.wrap(document["parameters"]), &(&1["kind"] == "wrapper"))

    names = Enum.map(wrapper, & &1["name"])

    document
    |> rewrite(:down, names)
    |> Map.put("parameters", calls)
    |> Map.put("expects", Enum.map(wrapper, &Map.drop(&1, ["kind", "default"])))
  end

  defp convert_document(other, _direction), do: other

  defp convert(repo, direction) do
    columns = Enum.map_join(@sections, ", ", &~s("#{&1}"))
    expects = if direction == :up, do: ", expects", else: ""

    %{rows: rows} =
      repo.query!("SELECT id, name, parameters#{expects}, #{columns} FROM pipelines")

    Enum.each(rows, fn row -> convert_row(repo, direction, row) end)
  end

  defp convert_row(repo, :up, [id, name, parameters, expects | sections]) do
    wrapper = for %{} = entry <- expects || [], do: Map.put(entry, "kind", "wrapper")
    rewritten = Enum.map(sections, &rewrite(&1, :up, nil))

    if wrapper != [] or rewritten != sections do
      repo.query!(
        ~s(UPDATE pipelines SET parameters = $1, "before" = $2, "implementation" = $3, ) <>
          ~s("after" = $4, "on_error" = $5 WHERE id = $6),
        [(parameters || []) ++ wrapper | rewritten] ++ [id]
      )

      Logger.info(
        "Pipeline #{name} (#{Ecto.UUID.load!(id)}): #{length(wrapper)} expected value(s) " <>
          "made wrapper parameters, provided rewritten to wrapper and input"
      )

      warn_twice(name, id, parameters || [], wrapper)
    end

    warn_bare(name, id, rewritten)
  end

  # A script that still reads `provided` after the rename uses the bare
  # global (`f(provided)`): it reads nil now, and its next save refuses
  # it. The operator is told which pipelines need a hand.
  defp warn_bare(name, id, sections) do
    if Enum.any?(sources(sections), &mentions_global?(&1, "provided")) do
      Logger.warning(
        "Pipeline #{name} (#{Ecto.UUID.load!(id)}): a script reads the bare global provided, " <>
          "which no longer exists; rewrite it to read input"
      )
    end
  end

  defp sources(%{"plugin" => "script", "settings" => %{"source" => source}})
       when is_binary(source),
       do: [source]

  defp sources(%{} = map), do: map |> Map.values() |> Enum.flat_map(&sources/1)
  defp sources(list) when is_list(list), do: Enum.flat_map(list, &sources/1)
  defp sources(_other), do: []

  # Before Q10 a call parameter and an expected value could share a name
  # (two namespaces). Both are kept: nothing is lost, and the pipeline's
  # next save refuses it ("parameter <n> (<name>): declared twice") until
  # one is renamed. The operator is told here which pipelines need it.
  defp warn_twice(name, id, parameters, wrapper) do
    names = for %{"name" => n} <- parameters, do: n

    case for(%{"name" => n} <- wrapper, n in names, do: n) do
      [] ->
        :ok

      twice ->
        Logger.warning(
          "Pipeline #{name} (#{Ecto.UUID.load!(id)}): #{Enum.join(twice, ", ")} is both a " <>
            "call parameter and an expected value; both are kept as parameters, and the " <>
            "pipeline cannot be saved until one of each pair is renamed"
        )
    end
  end

  defp convert_row(repo, :down, [id, name, parameters | sections]) do
    {wrapper, calls} = Enum.split_with(parameters || [], &(&1["kind"] == "wrapper"))
    names = Enum.map(wrapper, & &1["name"])
    rewritten = Enum.map(sections, &rewrite(&1, :down, names))

    if wrapper != [] or rewritten != sections do
      expects = Enum.map(wrapper, &Map.drop(&1, ["kind", "default"]))

      repo.query!(
        ~s(UPDATE pipelines SET parameters = $1, expects = $2, "before" = $3, ) <>
          ~s("implementation" = $4, "after" = $5, "on_error" = $6 WHERE id = $7),
        [calls, expects | rewritten] ++ [id]
      )

      Logger.info("Pipeline #{name} (#{Ecto.UUID.load!(id)}): wrapper parameters made expects")
    end
  end

  # -- up: provided -> wrapper (writes) and input (reads) --------------------

  @doc """
  The sections' rewrite on the way up, public only so a test can hold it
  to `Pipelines.WrapperUpgrade`'s (they must not drift).
  """
  def rewrite_up(value), do: rewrite(value, :up, nil)

  # A Script step's Lua source is renamed as Lua, and left out of the
  # template rewrite; no other node's text is Lua.
  defp rewrite(
         %{"plugin" => "script", "settings" => %{"source" => source} = settings} = step,
         direction,
         names
       )
       when is_binary(source) do
    renamed = if direction == :up, do: lua_up(source), else: lua_down(source, names)

    step
    |> Map.put("settings", Map.delete(settings, "source"))
    |> rewrite(direction, names)
    |> put_in(["settings", "source"], renamed)
  end

  defp rewrite(%{} = map, :up, _names) do
    Map.new(map, fn
      {key, %{"in" => "provided"} = location} when key in ["to", "target"] ->
        {key, location |> Map.put("in", "wrapper") |> Map.delete("path")}

      {key, value} ->
        {key, rewrite(value, :up, nil)}
    end)
    |> read_up()
  end

  # -- down: wrapper -> provided, and the reads of `names` back --------------

  defp rewrite(%{} = map, :down, names) do
    Map.new(map, fn
      {key, %{"in" => "wrapper"} = location} when key in ["to", "target"] ->
        {key, Map.put(location, "in", "provided")}

      {key, value} ->
        {key, rewrite(value, :down, names)}
    end)
    |> read_down(names)
  end

  defp rewrite(list, direction, names) when is_list(list),
    do: Enum.map(list, &rewrite(&1, direction, names))

  defp rewrite(text, :up, _names) when is_binary(text),
    do: String.replace(text, "${provided.", "${input.")

  defp rewrite(text, :down, names) when is_binary(text) do
    Enum.reduce(names, text, fn name, acc ->
      Regex.replace(~r/\$\{input\.#{Regex.escape(name)}(?=[.}])/, acc, "${provided.#{name}")
    end)
  end

  defp rewrite(other, _direction, _names), do: other

  # A read location and a condition (a map that is not a To row's `to`).
  defp read_up(%{"in" => "provided"} = map), do: Map.put(map, "in", "input")
  defp read_up(%{"type" => "provided", "name" => _name} = map), do: Map.put(map, "type", "input")
  defp read_up(map), do: map

  defp read_down(%{"in" => "input", "name" => name} = map, names),
    do: if(name in names, do: Map.put(map, "in", "provided"), else: map)

  defp read_down(%{"type" => "input", "name" => name} = map, names),
    do: if(name in names, do: Map.put(map, "type", "provided"), else: map)

  defp read_down(map, _names), do: map

  defp lua_up(source), do: rename_lua_global(source, "provided", "input")
  defp lua_down(source, names), do: rename_lua_global(source, "input", "provided", names)

  # -- Lua: rename a global where it is indexed, never in a string, a
  # comment or a field, and not when the script declares its own ----------

  # The import's `Pipelines.WrapperUpgrade.rename_lua_global/3` as it
  # stood when this migration was written, plus `names`: with a list, only
  # `from.<name>` / `from["<name>"]` for those names (the way down).
  defp rename_lua_global(source, from, to, names \\ :all) do
    list = scan(source, [])
    tokens = List.to_tuple(list)

    if declares?(list, tokens, from) do
      source
    else
      list
      |> Enum.with_index()
      |> Enum.map_join(fn {token, index} -> render(token, index, tokens, from, to, names) end)
    end
  end

  defp render({:ident, name}, index, tokens, name, to, names) do
    if indexed?(tokens, index) and not field?(tokens, index) and member?(tokens, index, names),
      do: to,
      else: name
  end

  defp render({_kind, text}, _index, _tokens, _from, _to, _names), do: text

  defp member?(_tokens, _index, :all), do: true

  defp member?(tokens, index, names) do
    case code_after(tokens, index + 1) do
      {at, {:other, "." <> rest}} when rest in ["", " "] ->
        case code_after(tokens, at + 1) do
          {_at, {:ident, name}} -> name in names
          _other -> false
        end

      {at, {:other, "[" <> rest}} when rest in ["", " "] ->
        case code_after(tokens, at + 1) do
          {_at, {:string, text}} -> String.slice(text, 1..-2//1) in names
          _other -> false
        end

      _other ->
        false
    end
  end

  # The index and token of the first token from `index` on that is not
  # space.
  defp code_after(tokens, index) when index >= tuple_size(tokens), do: nil

  defp code_after(tokens, index) do
    case elem(tokens, index) do
      {:space, _text} -> code_after(tokens, index + 1)
      token -> {index, token}
    end
  end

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
