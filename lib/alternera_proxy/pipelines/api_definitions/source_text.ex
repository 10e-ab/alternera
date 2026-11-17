defmodule AlterneraProxy.Pipelines.ApiDefinitions.SourceText do
  @moduledoc """
  `OpenApi.split/2` and `OpenApi.merge/3` on the YAML text rather than on
  the maps, so an imported file's comments and key order reach the stored
  sources (`ApiDefinition.source`, `Schema.source`) and come back out on
  Download.

    * `split/3` cuts the `components.schemas` block out of the file's
      text: each schema's lines become that schema's text, unindented, the
      comments right above its name included, and the document is what is
      left (with `components:` gone when nothing else was under it). Every
      `$ref` to `#/components/schemas/X` is rewritten in place to
      `registry:<namespace>/X` (not in a comment or a block scalar's
      prose), and a 3.0 file's `openapi:` line says
      3.1.0. JSON is turned into YAML first (`YamlSource.from_json/1`).
    * `merge/4` is the way back: the schemas' texts are put under
      `components.schemas`, under the document's `components:` or at its
      end, with their `registry:` references rewritten to components.

  Each text is checked against what the maps give (`split/2`, `merge/3`):
  one that does not read back the same is written from its map instead
  (`YamlSource.write/1`) and named in `rewritten`. That is where an anchor
  shared between two schemas, a schema in flow style
  (`Order: {type: object}`) or a 3.0 file's converted schemas
  (`OpenApi.to_31/1`) end up: correct, without their comments.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi
  alias AlterneraProxy.Pipelines.YamlSource
  alias AlterneraProxy.YamlText

  @type split :: %{
          document: String.t(),
          schemas: %{String.t() => String.t()},
          rewritten: [String.t()]
        }

  @doc """
  The file `text` cut into the document's text and each schema's, as
  `expected` (`{document, schemas}` from `OpenApi.split/2`) has them.
  `rewritten` names the texts written from their maps, `"document"` for
  the document.
  """
  @spec split(String.t(), String.t(), {map(), %{String.t() => map()}}) :: split()
  def split(text, namespace, {document, schemas}) do
    lines = text |> yaml() |> String.split("\n")
    {doc_lines, blocks} = cut(lines)

    cut_schemas =
      Map.new(blocks, fn {short, block} ->
        {namespace <> "/" <> short, block}
      end)

    {document_text, doc_rewritten} =
      doc_lines
      |> Enum.join("\n")
      |> to_registry(namespace)
      |> to_31_line()
      |> checked(document)

    {schema_texts, rewritten} =
      Enum.map_reduce(schemas, [], fn {name, body}, rewritten ->
        case Map.get(cut_schemas, name) do
          {:ok, block} ->
            case block |> Enum.join("\n") |> to_registry(namespace) |> checked(body) do
              {text, false} -> {{name, text}, rewritten}
              {text, true} -> {{name, text}, [name | rewritten]}
            end

          _inline_or_missing ->
            {{name, YamlSource.write(body)}, [name | rewritten]}
        end
      end)

    %{
      document: document_text,
      schemas: Map.new(schema_texts),
      rewritten: if(doc_rewritten, do: ["document"], else: []) ++ Enum.sort(rewritten)
    }
  end

  @doc """
  The stored document's text with the texts of the schemas it reaches
  under `components.schemas`, as `OpenApi.merge/3` gives the map:
  `{text, missing}`. `schemas` maps a registry name to its body and text.
  """
  @spec merge(String.t(), map(), String.t(), %{String.t() => %{body: map(), source: String.t()}}) ::
          {String.t(), [String.t()]}
  def merge(source, document, namespace, schemas) do
    lookup = fn name ->
      case Map.fetch(schemas, name) do
        {:ok, %{body: body}} -> {:ok, body}
        :error -> :error
      end
    end

    {expected, missing, reached} = OpenApi.merge_reached(document, namespace, lookup)
    key = &OpenApi.component_key(&1, namespace)

    text =
      if reached == [] do
        source
      else
        stitch(source, reached, schemas, key)
      end

    text =
      case YamlSource.read(text) do
        {:ok, ^expected, _text} -> text
        _other -> YamlSource.write(expected)
      end

    {text, missing}
  end

  @doc """
  `text` with servers that say `base_path`, the way OpenAPI says where the
  paths are. A document whose own `servers` give that base path
  (`BasePath.from_servers/1`, nil for none) keeps them as written;
  otherwise its `servers` block goes and, with a base path, `servers:
  [{url: base_path}]` comes after its `info` block (or first). So a file
  that is downloaded and imported again has the definition's base path,
  not the one the document came with.
  """
  @spec put_servers(String.t(), map(), String.t() | nil) :: String.t()
  def put_servers(text, document, base_path) do
    if BasePath.from_servers(document) == base_path do
      text
    else
      text |> String.split("\n") |> drop_top_key("servers") |> add_servers(base_path)
    end
  end

  defp drop_top_key(lines, key) do
    case top_key(lines, key) do
      {:ok, index} ->
        {_first, last} = block(lines, index, 0)
        drop_range(lines, index, max(last, index))

      :error ->
        lines
    end
  end

  defp add_servers(lines, nil), do: Enum.join(lines, "\n")

  defp add_servers(lines, base_path) do
    unit = unit(lines)
    entry = ["servers:", String.duplicate(" ", unit) <> "- url: " <> base_path]

    at =
      case top_key(lines, "info") do
        {:ok, index} ->
          {_first, last} = block(lines, index, 0)
          max(last, index) + 1

        :error ->
          0
      end

    {before, rest} = Enum.split(lines, at)
    Enum.join(before ++ entry ++ rest, "\n")
  end

  @doc """
  `text` with `additions` (`[{path, method, operation}]`, as
  `ApiDefinitions.AddPipeline` makes them) written into its `paths`: a
  method under a path the document has goes at the end of that path's
  block, a new path at the end of `paths` (an empty `paths: {}` opened
  into a block, a missing one added at the end), each written by
  `YamlSource.write/1` and indented as its neighbours. The rest of the
  text, comments included, stays as it is. A result that does not read
  back as `document` with the additions is written from that map instead.
  """
  @spec add_operations(String.t(), map(), [{String.t(), String.t(), map()}]) :: String.t()
  def add_operations(text, document, additions) do
    expected =
      Enum.reduce(additions, document, fn {path, method, operation}, document ->
        paths = Map.get(document, "paths") || %{}
        item = Map.get(paths, path) || %{}
        Map.put(document, "paths", Map.put(paths, path, Map.put(item, method, operation)))
      end)

    lines = String.split(text, "\n")
    unit = unit(lines)

    written =
      additions
      |> Enum.chunk_by(&elem(&1, 0))
      |> Enum.reduce(open_paths(lines), fn [{path, _m, _o} | _rest] = group, lines ->
        operations = Map.new(group, fn {_path, method, operation} -> {method, operation} end)
        put_path(lines, path, operations, unit)
      end)
      |> Enum.join("\n")

    case YamlSource.read(written) do
      {:ok, ^expected, _text} -> written
      _other -> YamlSource.write(expected)
    end
  end

  # A `paths:` block key to write under: the document's, its empty flow
  # `paths: {}` opened, or a new one at the end.
  defp open_paths(lines) do
    cond do
      top_key(lines, "paths") != :error ->
        lines

      index = Enum.find_index(lines, &Regex.match?(~r/\Apaths\s*:\s*\{\s*\}\s*(#.*)?\z/, &1)) ->
        List.replace_at(lines, index, "paths:")

      true ->
        {body, trailing} = split_trailing_blank(lines)
        body ++ ["paths:"] ++ trailing
    end
  end

  defp split_trailing_blank(lines) do
    trailing = lines |> Enum.reverse() |> Enum.take_while(&(String.trim(&1) == ""))
    {Enum.drop(lines, -length(trailing)), trailing}
  end

  defp put_path(lines, path, operations, unit) do
    {:ok, paths} = top_key(lines, "paths")
    {first, last} = block(lines, paths, 0)
    child = child_indent(lines, first, last) || unit

    case key_in(lines, path, first, last, child) do
      {:ok, index} ->
        {item_first, item_last} = block(lines, index, child)
        indent = child_indent(lines, item_first, item_last) || child + unit
        insert_after(lines, max(item_last, index), yaml_lines(operations, indent))

      :error ->
        insert_after(lines, max(last, paths), yaml_lines(%{path => operations}, child))
    end
  end

  defp yaml_lines(map, indent) do
    map
    |> YamlSource.write()
    |> String.trim_trailing("\n")
    |> String.split("\n")
    |> Enum.map(&indent_line(&1, indent))
  end

  defp insert_after(lines, index, new) do
    {before, rest} = Enum.split(lines, index + 1)
    before ++ new ++ rest
  end

  @doc """
  `text` with `fields` (`%{key => value}`) set on the operation at `path`
  and `method` (lower case) of `document`, the map `text` reads as: a key
  the operation has is written over, its lines replaced; a new one goes at
  the end of the operation's block. Each is written by `YamlSource.write/1`
  and indented as its neighbours, so the comments inside a replaced key
  go and every other line stays as it is. A text whose operation is not a
  block under `paths`, or a result that does not read back as `document`
  with the fields set, is written from that map instead.
  """
  @spec put_operation_fields(String.t(), map(), {String.t(), String.t()}, map()) :: String.t()
  def put_operation_fields(text, document, {path, method}, fields) do
    expected =
      update_in(document, ["paths", path, method], fn operation ->
        Map.merge(operation || %{}, fields)
      end)

    lines = String.split(text, "\n")
    unit = unit(lines)

    written =
      Enum.reduce_while(Enum.sort(fields), {:ok, lines}, fn {key, value}, {:ok, lines} ->
        case operation_block(lines, path, method, unit) do
          {:ok, block} -> {:cont, {:ok, put_field(lines, block, key, value)}}
          :error -> {:halt, :error}
        end
      end)

    with {:ok, lines} <- written,
         joined = Enum.join(lines, "\n"),
         {:ok, ^expected, _text} <- YamlSource.read(joined) do
      joined
    else
      _other -> YamlSource.write(expected)
    end
  end

  # The operation's key line, the range of its block and the indentation
  # of its keys.
  defp operation_block(lines, path, method, unit) do
    with {:ok, paths} <- top_key(lines, "paths"),
         {first, last} = block(lines, paths, 0),
         indent when is_integer(indent) <- child_indent(lines, first, last),
         {:ok, item} <- key_in(lines, path, first, last, indent),
         {item_first, item_last} = block(lines, item, indent),
         item_indent when is_integer(item_indent) <- child_indent(lines, item_first, item_last),
         {:ok, at} <- key_in(lines, method, item_first, item_last, item_indent) do
      {op_first, op_last} = block(lines, at, item_indent)
      {:ok, {at, op_first, op_last, child_indent(lines, op_first, op_last) || item_indent + unit}}
    else
      _other -> :error
    end
  end

  defp put_field(lines, {at, first, last, indent}, key, value) do
    new = yaml_lines(%{key => value}, indent)

    case Enum.find(first..last//1, &field_line?(Enum.at(lines, &1), key, indent)) do
      nil ->
        insert_after(lines, max(last, at), new)

      index ->
        {_first, field_last} = block(lines, index, indent)
        {before, rest} = Enum.split(lines, index)
        before ++ new ++ Enum.drop(rest, max(field_last, index) - index + 1)
    end
  end

  # `key:` at `indent`, with its value on the line or under it.
  defp field_line?(line, key, indent) do
    indent(line) == indent and
      Regex.match?(~r/\A\s*["']?#{Regex.escape(key)}["']?\s*:(\s|\z)/, line)
  end

  # ---- Cutting ---------------------------------------------------------------

  defp yaml(text) do
    if YamlSource.json?(text) do
      case YamlSource.from_json(text) do
        {:ok, yaml} -> yaml
        {:error, _message} -> text
      end
    else
      text
    end
  end

  # `{document lines, [{short name, {:ok, lines} | :inline}]}`.
  defp cut(lines) do
    with {:ok, components} <- top_key(lines, "components"),
         {first, last} = block(lines, components, 0),
         child when child != nil <- child_indent(lines, first, last),
         {:ok, schemas} <- key_in(lines, "schemas", first, last, child) do
      {s_first, s_last} = block(lines, schemas, child)
      blocks = schema_blocks(Enum.slice(lines, s_first..s_last//1))

      rest = List.delete_at(lines, schemas) |> drop_range(s_first - 1, s_last - 1)

      {drop_empty_components(rest, components), blocks}
    else
      _none -> {lines, []}
    end
  end

  defp drop_range(lines, first, last) when last < first, do: lines

  defp drop_range(lines, first, last),
    do: Enum.take(lines, first) ++ Enum.drop(lines, last + 1)

  # A `components:` left with nothing but blank and comment lines goes.
  defp drop_empty_components(lines, components) do
    {first, last} = block(lines, components, 0)

    if Enum.all?(Enum.slice(lines, first..last//1), &blank_or_comment?/1),
      do: drop_range(lines, components, last),
      else: lines
  end

  defp top_key(lines, key) do
    case Enum.find_index(lines, &key_line?(&1, key, 0)) do
      nil -> :error
      index -> {:ok, index}
    end
  end

  defp key_in(lines, key, first, last, indent) do
    first..last//1
    |> Enum.find(&key_line?(Enum.at(lines, &1), key, indent))
    |> case do
      nil -> :error
      index -> {:ok, index}
    end
  end

  # `key:` at `indent`, its value under it (nothing but a comment after
  # the colon).
  defp key_line?(line, key, indent) do
    indent(line) == indent and
      Regex.match?(~r/\A\s*["']?#{Regex.escape(key)}["']?\s*:\s*(#.*)?\z/, line)
  end

  # The lines under the key on line `index` whose indentation is `indent`:
  # `{first, last}` (last < first when there are none). Blank and comment
  # lines at its end that are not indented under it belong to what follows.
  defp block(lines, index, indent) do
    after_key =
      lines
      |> Enum.with_index()
      |> Enum.drop(index + 1)
      |> Enum.take_while(fn {line, _i} -> blank_or_comment?(line) or indent(line) > indent end)
      |> Enum.reverse()
      |> Enum.drop_while(fn {line, _i} -> blank_or_comment?(line) and indent(line) <= indent end)
      |> Enum.reverse()

    case after_key do
      [] -> {index + 1, index}
      [{_line, first} | _rest] -> {first, elem(List.last(after_key), 1)}
    end
  end

  defp child_indent(lines, first, last) do
    lines
    |> Enum.slice(first..last//1)
    |> Enum.find(&(not blank_or_comment?(&1)))
    |> case do
      nil -> nil
      line -> indent(line)
    end
  end

  # Each schema's lines: its name's line opens it, the comment lines right
  # above it go with it.
  defp schema_blocks(lines) do
    indent = child_indent(lines, 0, length(lines) - 1)

    lines
    |> Enum.chunk_while(
      {[], []},
      fn line, {pending, current} ->
        cond do
          blank_or_comment?(line) and indent(line) <= (indent || 0) ->
            {:cont, {pending ++ [line], current}}

          not blank_or_comment?(line) and indent(line) == indent ->
            if current == [],
              do: {:cont, {[], pending ++ [line]}},
              else: {:cont, current, {[], pending ++ [line]}}

          true ->
            {:cont, {[], current ++ pending ++ [line]}}
        end
      end,
      fn
        {_pending, []} -> {:cont, {[], []}}
        {pending, current} -> {:cont, current ++ pending, {[], []}}
      end
    )
    |> Enum.flat_map(&schema_block(&1, indent))
  end

  defp schema_block(lines, indent) do
    {comments, [key_line | body]} = Enum.split_while(lines, &blank_or_comment?/1)
    comments = Enum.drop_while(comments, &(String.trim(&1) == ""))

    case Regex.run(~r/\A\s*(?:"([^"]+)"|'([^']+)'|([^\s:#'"][^:#]*?))\s*:(.*)\z/, key_line) do
      [_all | groups] ->
        {name, value} = key_parts(groups)
        value = String.trim(value)

        cond do
          value == "" ->
            body_indent = child_indent(body, 0, length(body) - 1) || indent + 2

            text =
              Enum.map(comments, &unindent(&1, indent)) ++
                Enum.map(trim_trailing_blank(body), &unindent(&1, body_indent))

            [{name, {:ok, text}}]

          String.starts_with?(value, "#") ->
            text =
              Enum.map(comments, &unindent(&1, indent)) ++
                [value] ++
                Enum.map(trim_trailing_blank(body), fn line ->
                  unindent(line, child_indent(body, 0, length(body) - 1) || indent + 2)
                end)

            [{name, {:ok, text}}]

          true ->
            [{name, :inline}]
        end

      nil ->
        []
    end
  end

  defp key_parts([quoted, single, plain, value]),
    do: {Enum.find([quoted, single, plain], &(&1 != "")), value}

  defp key_parts([quoted, single, plain]),
    do: {Enum.find([quoted, single, plain], &(&1 != "")), ""}

  defp trim_trailing_blank(lines),
    do: lines |> Enum.reverse() |> Enum.drop_while(&(String.trim(&1) == "")) |> Enum.reverse()

  defp unindent(line, n) do
    drop = min(indent(line), n)
    binary_part(line, drop, byte_size(line) - drop)
  end

  defp blank_or_comment?(line) do
    trimmed = String.trim(line)
    trimmed == "" or String.starts_with?(trimmed, "#")
  end

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line, " "))

  # `$ref: '#/components/schemas/X'` (any quoting) to `registry:<ns>/X`; a
  # reference into a schema (`…/X/properties/y`) stays.
  @to_registry ~r/(\$ref["']?\s*:\s*)(["']?)#\/components\/schemas\/([A-Za-z0-9_.\-]+)\2(?=\s|,|}|\]|$)/m

  defp to_registry(text, namespace) do
    map_yaml_lines(text, fn line ->
      Regex.replace(@to_registry, line, fn _all, pre, quote, name ->
        pre <> quote <> "registry:" <> namespace <> "/" <> name <> quote
      end)
    end)
  end

  # `fun` on each line of `text` that is YAML: not a comment, and not a
  # line of a block scalar (`description: |` and the lines indented under
  # it), whose text is prose that may well quote a `$ref`. Rewriting one
  # there would change the value, and the check would then write the whole
  # text from its map, its comments lost.
  defp map_yaml_lines(text, fun) do
    text
    |> String.split("\n")
    |> Enum.map_reduce(nil, fn line, scalar_indent ->
      cond do
        scalar_indent != nil and
            (String.trim(line) == "" or indent(line) > scalar_indent) ->
          {line, scalar_indent}

        blank_or_comment?(line) ->
          {line, nil}

        YamlText.block_scalar?(line) ->
          {fun.(line), indent(line)}

        true ->
          {fun.(line), nil}
      end
    end)
    |> elem(0)
    |> Enum.join("\n")
  end

  defp to_31_line(text),
    do: Regex.replace(~r/^(openapi\s*:\s*)(["']?)3\.0\.\d+\2/m, text, "\\g{1}\\g{2}3.1.0\\g{2}")

  # `{text, rewritten?}`: the text when it reads back as `expected`, else
  # `expected` written out.
  defp checked(text, expected) do
    text = if String.ends_with?(text, "\n"), do: text, else: text <> "\n"

    case YamlSource.read(text) do
      {:ok, ^expected, text} -> {text, false}
      _other -> {YamlSource.write(expected), true}
    end
  end

  # ---- Stitching -------------------------------------------------------------

  @from_registry ~r/(\$ref["']?\s*:\s*)(["']?)registry:([^\s"',}\]]+)\2/

  defp to_components(text, names, key) do
    map_yaml_lines(text, fn line ->
      Regex.replace(@from_registry, line, fn all, pre, quote, name ->
        if name in names do
          quote = if quote == "", do: "'", else: quote
          pre <> quote <> "#/components/schemas/" <> key.(name) <> quote
        else
          all
        end
      end)
    end)
  end

  defp stitch(source, reached, schemas, key) do
    lines = source |> String.trim_trailing() |> String.split("\n")
    unit = unit(lines)

    entries =
      reached
      |> Enum.sort_by(key)
      |> Enum.flat_map(fn name ->
        body =
          schemas
          |> Map.fetch!(name)
          |> Map.fetch!(:source)
          |> to_components(reached, key)
          |> String.trim_trailing()
          |> String.split("\n")
          |> Enum.map(&indent_line(&1, unit * 3))

        [String.duplicate(" ", unit * 2) <> key.(name) <> ":" | body]
      end)

    block = [String.duplicate(" ", unit) <> "schemas:" | entries]
    lines = lines |> Enum.join("\n") |> to_components(reached, key) |> String.split("\n")

    case top_key(lines, "components") do
      {:ok, index} ->
        {before, [components | rest]} = Enum.split(lines, index)
        Enum.join(before ++ [components | block] ++ rest, "\n") <> "\n"

      :error ->
        Enum.join(lines ++ ["components:" | block], "\n") <> "\n"
    end
  end

  defp indent_line("", _n), do: ""
  defp indent_line(line, n), do: String.duplicate(" ", n) <> line

  # The document's indentation step: its first indented line's, else 2.
  defp unit(lines) do
    lines
    |> Enum.reject(&blank_or_comment?/1)
    |> Enum.map(&indent/1)
    |> Enum.find(&(&1 > 0))
    |> Kernel.||(2)
  end
end
