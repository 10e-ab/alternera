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
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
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

  # The key paths, list items left out, under which an `examples:` key is
  # a map of named examples that `Examples.extract/1` reads out (`*` any
  # one key). `components.pathItems` items take the path item patterns.
  @item_examples [
    ~w(parameters examples),
    ~w(* parameters examples),
    ~w(* requestBody content * examples),
    ~w(* responses * content * examples),
    ~w(* responses * headers * examples)
  ]
  @example_paths Enum.map(@item_examples, &["paths", "*" | &1]) ++
                   Enum.map(@item_examples, &["components", "pathItems", "*" | &1]) ++
                   [
                     ~w(components parameters * examples),
                     ~w(components headers * examples),
                     ~w(components requestBodies * content * examples),
                     ~w(components responses * content * examples),
                     ~w(components responses * headers * examples)
                   ]

  @doc """
  The document's text `text` without the named examples
  `Examples.extract/1` takes out of it, `expected` the map it gives:
  `{text, rewritten?}`. Each `examples:` block at one of those positions
  goes, its lines and the lines under it, and so does `components.examples`
  when `expected` keeps none of it (and `components:` when nothing is left
  under it); every other line stays, comments included. A text that does
  not read back as `expected` (an `examples:` in flow style inside a line,
  or one that starts a list item) is written from the map instead,
  `rewritten?` true.
  """
  @spec drop_examples(String.t(), map()) :: {String.t(), boolean()}
  def drop_examples(text, expected) do
    lines = String.split(text, "\n")
    drop_components_examples? = get_in(expected, ["components", "examples"]) == nil

    ranges =
      lines
      |> nodes()
      |> Enum.filter(fn node ->
        keys = Enum.filter(node.path, &is_binary/1)

        node.kind == :key and not node.dash? and List.last(keys) == "examples" and
          (example_path?(keys) or (drop_components_examples? and keys == ~w(components examples)))
      end)
      |> Enum.map(&{&1.index, node_end(lines, &1)})

    kept =
      lines
      |> Enum.with_index()
      |> Enum.reject(fn {_line, i} ->
        Enum.any?(ranges, fn {first, last} -> i >= first and i <= last end)
      end)
      |> Enum.map(&elem(&1, 0))
      |> drop_empty_top_key("components")
      |> Enum.join("\n")

    checked(kept, expected)
  end

  @doc """
  `text`, which reads as `document`, with the named examples `expanded`
  has beyond it (`Examples.expand/2` of `document`) written in: an
  `examples:` block under each object that gained one, indented as that
  object's other keys, every other line as it was. When `expanded` differs
  from `document` in anything else (a shared parameter or body copied into
  an operation to carry its example), or the result does not read back as
  `expanded`, the text is written from `expanded` instead. `{text,
  rewritten?}`.

  `order` (`Examples.order/2` of `expanded`) is the order of the keys of
  each `examples` map, in a block written in and in a text written from
  `expanded` alike; a map it does not name has its keys alphabetically.
  """
  @spec put_examples(String.t(), map(), map(), Examples.order()) :: {String.t(), boolean()}
  def put_examples(text, document, expanded, order \\ []) do
    if document == expanded do
      {text, false}
    else
      keys = Map.new(order, &{&1["path"], &1["keys"]})

      with {:ok, inserts} <- inserts(document, expanded, []),
           lines = String.split(text, "\n"),
           {:ok, lines} <- insert_all(lines, nodes(lines), inserts, keys),
           {:ok, text} <- reads_as(Enum.join(lines, "\n"), expanded) do
        {text, false}
      else
        :incompatible -> {YamlSource.write(Examples.in_order(expanded, order)), true}
      end
    end
  end

  defp reads_as(text, expected) do
    text = if String.ends_with?(text, "\n"), do: text, else: text <> "\n"

    case YamlSource.read(text) do
      {:ok, ^expected, text} -> {:ok, text}
      _other -> :incompatible
    end
  end

  # The objects that gained an `examples` key and nothing else, by path
  # (`{:item, n}` for a list element), or `:incompatible`.
  defp inserts(same, same, _path), do: {:ok, []}

  defp inserts(%{} = before, %{"examples" => examples} = after_, path)
       when not is_map_key(before, "examples") do
    if Map.delete(after_, "examples") == before,
      do: {:ok, [{Enum.reverse(path), examples}]},
      else: inserts_in(before, after_, path)
  end

  defp inserts(%{} = before, %{} = after_, path), do: inserts_in(before, after_, path)

  defp inserts(before, after_, path)
       when is_list(before) and is_list(after_) and length(before) == length(after_) do
    before
    |> Enum.zip(after_)
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{b, a}, i}, {:ok, acc} ->
      case inserts(b, a, [{:item, i} | path]) do
        {:ok, more} -> {:cont, {:ok, acc ++ more}}
        :incompatible -> {:halt, :incompatible}
      end
    end)
  end

  defp inserts(_before, _after, _path), do: :incompatible

  defp inserts_in(before, after_, path) do
    if Enum.sort(Map.keys(before)) == Enum.sort(Map.keys(after_)) do
      Enum.reduce_while(before, {:ok, []}, fn {key, value}, {:ok, acc} ->
        case inserts(value, Map.fetch!(after_, key), [to_string(key) | path]) do
          {:ok, more} -> {:cont, {:ok, acc ++ more}}
          :incompatible -> {:halt, :incompatible}
        end
      end)
    else
      :incompatible
    end
  end

  # Each block written after the last line of its object, bottom first so
  # the indexes above stay put.
  defp insert_all(lines, nodes, inserts, keys) do
    by_path = Map.new(nodes, &{&1.path, &1})

    inserts
    |> Enum.reduce_while({:ok, []}, fn {path, examples}, {:ok, acc} ->
      case Map.fetch(by_path, path) do
        {:ok, %{inline?: false} = node} ->
          case child_column(lines, node) do
            nil ->
              {:halt, :incompatible}

            col ->
              examples = ordered(examples, path, keys)
              {:cont, {:ok, [{node_end(lines, node), col, examples} | acc]}}
          end

        _flow_or_missing ->
          {:halt, :incompatible}
      end
    end)
    |> case do
      {:ok, at} ->
        lines =
          at
          |> Enum.sort_by(&elem(&1, 0), :desc)
          |> Enum.reduce(lines, fn {last, col, examples}, lines ->
            insert_after(lines, last, yaml_lines(%{"examples" => examples}, col))
          end)

        {:ok, lines}

      :incompatible ->
        :incompatible
    end
  end

  # The `examples` map of the object at `path` with its keys in the order
  # `keys` has for it (a list item is `{:item, n}` here, `n` there).
  defp ordered(examples, path, keys) do
    at =
      Enum.map(path, fn
        {:item, n} -> n
        key -> key
      end)

    case Map.fetch(keys, at ++ ["examples"]) do
      {:ok, order} -> Examples.keyed(examples, order)
      :error -> examples
    end
  end

  # The column the object's keys are at: a list item's first key (on its
  # dash line or under it), a mapping key's first child line.
  defp child_column(_lines, %{kind: :item, key_col: col}) when is_integer(col), do: col

  defp child_column(lines, node) do
    lines
    |> Enum.drop(node.index + 1)
    |> Enum.take(node_end(lines, node) - node.index)
    |> Enum.reject(&blank_or_comment?/1)
    |> case do
      [first | _rest] -> YamlText.indent(first)
      [] -> nil
    end
  end

  defp example_path?(path) do
    Enum.any?(@example_paths, fn pattern ->
      length(pattern) == length(path) and
        Enum.all?(Enum.zip(pattern, path), fn {want, got} -> want == "*" or want == got end)
    end)
  end

  # Every block mapping key and list item of `lines`, with its path from
  # the top (`{:item, n}` for the n-th element of a sequence): `%{index,
  # path, kind (:key | :item), col (the key's, or the dash's), dash? (a key
  # on a dash line), inline? (a key with its value on its line), key_col
  # (a list item's key on its dash line)}`. The lines of a block scalar are
  # skipped.
  defp nodes(lines) do
    {nodes, _stack, _scalar} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], [], nil}, fn {line, index}, {acc, stack, scalar} ->
        trimmed = String.trim(line)
        indent = YamlText.indent(line)

        cond do
          scalar != nil and (trimmed == "" or indent > scalar) ->
            {acc, stack, scalar}

          trimmed == "" or String.starts_with?(trimmed, "#") ->
            {acc, stack, nil}

          true ->
            line_nodes(line, index, acc, stack)
        end
      end)

    Enum.reverse(nodes)
  end

  # A list item's dash: the item node, the stack with the item on it, and
  # what follows the dash on the line.
  defp list_item(line, index, acc, stack, whole, spaces) do
    dash_col = String.length(spaces)
    stack = Enum.drop_while(stack, fn {c, _seg} -> c > dash_col end)

    {stack, n} =
      case stack do
        [{^dash_col, {:item, n}} | rest] -> {rest, n + 1}
        _other -> {stack, 0}
      end

    stack = [{dash_col, {:item, n}} | stack]
    rest = binary_part(line, byte_size(whole), byte_size(line) - byte_size(whole))
    key_col = if key_text(rest), do: String.length(whole), else: nil

    item = %{
      index: index,
      path: path(stack),
      kind: :item,
      col: dash_col,
      dash?: false,
      inline?: false,
      key_col: key_col
    }

    {stack, [item | acc], rest, String.length(whole), true}
  end

  @dash ~r/\A(\s*)-(\s+|\z)/
  @key ~r/\A(?:"([^"]*)"|'([^']*)'|([^\s#"'\[{][^:]*?))\s*:(?:\s+(.*?))?\s*\z/

  defp line_nodes(line, index, acc, stack) do
    {stack, acc, rest, col, dash?} =
      case Regex.run(@dash, line) do
        [whole, spaces, _gap] ->
          list_item(line, index, acc, stack, whole, spaces)

        nil ->
          {stack, acc, String.trim_leading(line), YamlText.indent(line), false}
      end

    case key_text(rest) do
      {key, value} ->
        stack = Enum.drop_while(stack, fn {c, _seg} -> c >= col end)
        stack = [{col, key} | stack]
        inline? = value not in [nil, ""] and not String.starts_with?(value, "#")
        scalar = if YamlText.block_scalar?(line), do: col, else: nil

        node = %{
          index: index,
          path: path(stack),
          kind: :key,
          col: col,
          dash?: dash?,
          inline?: inline? and scalar == nil,
          key_col: nil
        }

        {[node | acc], stack, scalar}

      nil ->
        {acc, stack, nil}
    end
  end

  defp key_text(text) do
    case Regex.run(@key, text) do
      [_all | groups] ->
        [double, single, plain | value] = groups ++ List.duplicate("", 4 - length(groups))
        key = Enum.find([double, single, plain], &(&1 != "")) || ""
        {key, List.first(value)}

      nil ->
        nil
    end
  end

  defp path(stack), do: stack |> Enum.reverse() |> Enum.map(&elem(&1, 1))

  # The last line of a node's block: the lines under it indented deeper
  # than its column, trailing blank and comment lines left to what follows.
  defp node_end(lines, node) do
    lines
    |> Enum.drop(node.index + 1)
    |> Enum.with_index(node.index + 1)
    |> Enum.take_while(fn {line, _i} ->
      blank_or_comment?(line) or YamlText.indent(line) > node.col
    end)
    |> Enum.reverse()
    |> Enum.drop_while(fn {line, _i} -> blank_or_comment?(line) end)
    |> case do
      [{_line, last} | _rest] -> last
      [] -> node.index
    end
  end

  # A top-level `key:` with nothing under it left goes.
  defp drop_empty_top_key(lines, key) do
    case Enum.find_index(lines, &Regex.match?(~r/\A#{key}\s*:\s*(#.*)?\z/, &1)) do
      nil ->
        lines

      index ->
        under =
          lines
          |> Enum.drop(index + 1)
          |> Enum.take_while(
            &(String.trim(&1) == "" or String.starts_with?(&1, " ") or
                String.starts_with?(String.trim(&1), "#"))
          )

        if Enum.all?(
             under,
             &(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#"))
           ),
           do: List.delete_at(lines, index),
           else: lines
    end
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

  # A schema's own pointers (`'#/$defs/X'`) with its component's path in
  # front, as `OpenApi.merge_reached/3` writes them. Only a quoted `#`
  # can be one: unquoted, YAML reads it as a comment. A pointer already
  # into `#/components/` names another component and stays as it is.
  @own_ref ~r/(\$ref["']?\s*:\s*)(["'])#(?!\/components\/)(\/[^"'\s]*)?\2/

  defp own_to_component(text, nil), do: text

  defp own_to_component(text, prefix) do
    map_yaml_lines(text, fn line ->
      Regex.replace(@own_ref, line, fn _all, pre, quote, rest ->
        pre <> quote <> prefix <> rest <> quote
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
        schema = Map.fetch!(schemas, name)

        body =
          schema.source
          |> own_to_component(OpenApi.own_ref_prefix(schema.body, key.(name)))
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
