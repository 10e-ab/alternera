defmodule AlterneraProxy.Pipelines.PipelineText do
  @moduledoc """
  A pipeline as text, for the flow's Text layout: the YAML the export
  writes (`ExportImport.Exporter`), without its header (`format_version`,
  `resource_type`, `id`) and the tests, read back into the pipeline's
  stored shape. History's text diff shows the same YAML, so what the Text
  layout edits is what a version compares.

    * `render/2` writes a pipeline (atom keys, as `Editing.Document.to_stored/1`
      gives it) with its keys in reading order; a field without a value and
      an empty list or map of the pipeline's own are left out. A step's
      settings are its `configuration`, and a Call step names the pipeline
      it calls (`pipeline_name`) beside its id.
    * `parse/2` reads such a text back: string keys, a step's
      `configuration` under `settings`, a Call step's `pipeline_name`
      resolved to its id where the id is missing or names another. What it
      cannot read (YAML it cannot parse, a field it does not know, a node
      that is neither a step of a known plugin nor a container) is refused
      with the line it is on, and nothing is read.
    * `diagnostics/2` places a save check's errors and warnings
      (`Pipelines.Validation`) on the lines they are about: a node's on the
      line of its `id`, a field's on its key.

  Comments and the order the user wrote the keys in do not survive a read:
  the pipeline is stored as data, not as text.
  """

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Plugins

  @fields ~w(name description enabled private host_pattern conditions priority deadline_ms
             body_max_bytes over_limit failure_log_level labels parameters context)
  @collections ~w(conditions labels parameters context)
  @containers ~w(choice try cache)

  # A key whose value is a block scalar (`|`, `|-`, `>`, …): the lines
  # under it are its text, not YAML.
  @block_scalar ~r/:\s*[|>][-+0-9]*\s*(#.*)?$/

  # A Script step's compile error, which names the line of its source.
  @script_line ~r/\A(.*does not compile: )line (\d+): (.*)\z/s

  @type diagnostic :: %{line: pos_integer(), severity: String.t(), message: String.t()}

  @doc """
  The pipeline as text. `names` maps the ids of the pipelines its Call
  steps call to their names.
  """
  @spec render(map(), %{String.t() => String.t()}) :: String.t()
  def render(pipeline, names \\ %{}) when is_map(pipeline) do
    pipeline
    |> Map.take(Enum.map(@fields ++ Flow.names(), &String.to_existing_atom/1))
    # No id: the export's tests are read by it, and the text has none.
    |> Map.put(:id, nil)
    |> Exporter.export_pipeline(names, %{})
    |> Map.drop(~w(format_version resource_type id tests))
    |> Map.reject(fn {key, value} ->
      is_nil(value) or (key in @collections and value in [[], %{}])
    end)
    |> Exporter.pipeline_yaml()
    |> String.replace_prefix("---\n", "")
  end

  @doc """
  The text read back as the pipeline's fields and lists (string keys), or
  the reasons it cannot be, each on its line. `names` maps pipeline names
  to ids, for a Call step that names the pipeline it calls.
  """
  @spec parse(String.t(), %{String.t() => String.t()}) :: {:ok, map()} | {:error, [diagnostic()]}
  def parse(text, names \\ %{}) when is_binary(text) do
    with {:ok, data} <- read_yaml(text),
         :ok <- known_fields(data, text),
         {:ok, sections} <- read_sections(data, text, names) do
      fields =
        Map.new(@fields, fn field -> {field, Map.get(data, field, empty(field))} end)

      {:ok, Map.merge(fields, sections)}
    end
  end

  defp empty("labels"), do: %{}
  # The export writes `private` only for a private pipeline.
  defp empty("private"), do: false
  defp empty(field) when field in @collections, do: []
  defp empty(_field), do: nil

  defp read_yaml(text) do
    if String.trim(text) == "" do
      {:error, [error(1, "The pipeline is empty.")]}
    else
      case YamlElixir.read_from_string(text) do
        {:ok, %{} = data} ->
          {:ok, data}

        {:ok, _other} ->
          {:error, [error(1, "The pipeline must be a map of fields (name: …, before: […], …).")]}

        {:error, %YamlElixir.ParsingError{} = error} ->
          {:error,
           [error(yaml_error_line(text, max(error.line || 1, 1)), "YAML: #{error.message}")]}
      end
    end
  end

  # The line a YAML error is about. The parser names the line it gave up
  # on, which for a `[` or `{` never closed, or a quote never closed, is
  # where the text ran out of lines to close it in: the line it opened on
  # is meant (`open_line/1`).
  defp yaml_error_line(text, reported) do
    text
    |> String.split("\n")
    |> Enum.take(reported)
    |> open_line()
    |> Kernel.||(reported)
  end

  # The line (1-based) of the outermost flow collection or quoted scalar
  # still open at the end of `lines`, or nil. A block scalar's lines (a
  # Script step's Lua) are skipped: its brackets and quotes are not YAML's.
  # A bracket or quote opens one only where a value starts (after a key's
  # colon, a dash, a comma or another bracket); elsewhere it is part of a
  # plain scalar.
  defp open_line(lines) do
    initial = %{depth: 0, quote: nil, opened: nil, block: nil}

    lines
    |> Enum.with_index(1)
    |> Enum.reduce(initial, &scan_line/2)
    |> case do
      %{depth: 0, quote: nil} -> nil
      %{opened: opened} -> opened
    end
  end

  defp scan_line({line, number}, state) do
    indent = indent(line)

    if state.block != nil and (String.trim(line) == "" or indent > state.block) do
      state
    else
      state = scan_chars(line, number, %{state | block: nil})

      if state.depth == 0 and state.quote == nil and Regex.match?(@block_scalar, line),
        do: %{state | block: indent},
        else: state
    end
  end

  # `prev` is the last character before this one that is not a space,
  # `space?` whether a space (or the line's start) came right before it.
  defp scan_chars(line, number, state), do: scan_chars(line, number, nil, true, state)

  defp scan_chars(<<>>, _number, _prev, _space?, state), do: state

  # In a quoted scalar: an escape (`\\"` in double quotes, `''` in single)
  # does not close it.
  defp scan_chars(<<?\\, _escaped, rest::binary>>, number, prev, _space?, %{quote: ?"} = state),
    do: scan_chars(rest, number, prev, false, state)

  defp scan_chars(<<?', ?', rest::binary>>, number, prev, _space?, %{quote: ?'} = state),
    do: scan_chars(rest, number, prev, false, state)

  defp scan_chars(<<q, rest::binary>>, number, _prev, _space?, %{quote: q} = state),
    do: scan_chars(rest, number, q, false, close(%{state | quote: nil}))

  defp scan_chars(<<_c, rest::binary>>, number, prev, _space?, %{quote: q} = state)
       when q != nil,
       do: scan_chars(rest, number, prev, false, state)

  defp scan_chars(<<c, rest::binary>>, number, prev, _space?, state) when c in [?\s, ?\t],
    do: scan_chars(rest, number, prev, true, state)

  # A comment: the rest of the line is not YAML.
  defp scan_chars(<<?#, _rest::binary>>, _number, _prev, true, state), do: state

  defp scan_chars(<<c, rest::binary>>, number, prev, _space?, state),
    do:
      scan_chars(
        rest,
        number,
        c,
        false,
        token(c, prev in [nil, ?:, ?-, ?,, ?[, ?{], number, state)
      )

  # What a character outside a quoted scalar opens or closes; `start?`
  # whether a value may start at it.
  defp token(c, true, number, state) when c in [?", ?'], do: open(%{state | quote: c}, number)

  defp token(c, start?, number, state) when c in [?[, ?{] and (start? or state.depth > 0),
    do: open(%{state | depth: state.depth + 1}, number)

  defp token(c, _start?, _number, %{depth: depth} = state) when c in [?], ?}] and depth > 0,
    do: close(%{state | depth: depth - 1})

  defp token(_c, _start?, _number, state), do: state

  # The outermost open thing's line is kept; once nothing is open it goes.
  defp open(%{opened: nil} = state, number), do: %{state | opened: number}
  defp open(state, _number), do: state

  defp close(%{depth: 0, quote: nil} = state), do: %{state | opened: nil}
  defp close(state), do: state

  defp known_fields(data, text) do
    known = @fields ++ Flow.names()

    case Enum.reject(Map.keys(data), &(&1 in known)) do
      [] ->
        :ok

      unknown ->
        {:error,
         Enum.map(unknown, fn key ->
           error(
             key_line(text, to_string(key)) || 1,
             "Unknown field #{inspect(key)}. A pipeline has #{Enum.join(known, ", ")}."
           )
         end)}
    end
  end

  defp read_sections(data, text, names) do
    {sections, errors} =
      Enum.map_reduce(Flow.names(), [], fn name, errors ->
        case Map.get(data, name) do
          nil ->
            {{name, []}, errors}

          nodes when is_list(nodes) ->
            {nodes, found} = read_nodes(nodes, name, text, names)
            {{name, nodes}, errors ++ found}

          _other ->
            {{name, []},
             errors ++ [error(key_line(text, name) || 1, "#{name} must be a list of steps.")]}
        end
      end)

    case errors do
      [] -> {:ok, Map.new(sections)}
      errors -> {:error, errors}
    end
  end

  defp read_nodes(nodes, where, text, names) do
    {nodes, errors} =
      nodes
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {node, index}, errors ->
        {node, found} = read_node(node, "#{where}/#{index}", text, names)
        {node, errors ++ found}
      end)

    {nodes, errors}
  end

  defp read_node(%{"type" => type} = node, path, text, names) when type in @containers do
    Enum.reduce(container_lists(node), {node, []}, fn {get, put}, {node, errors} ->
      case get.(node) do
        nil ->
          {node, errors}

        nodes when is_list(nodes) ->
          {nodes, found} = read_nodes(nodes, path, text, names)
          {put.(node, nodes), errors ++ found}

        _other ->
          {node, errors ++ [error(node_line(text, node, path), "#{path}: steps must be a list.")]}
      end
    end)
  end

  defp read_node(%{"type" => type} = node, path, text, _names) do
    {node,
     [
       error(
         node_line(text, node, path),
         "#{label(node, path)}: unknown type #{inspect(type)} (#{Enum.join(@containers, ", ")})."
       )
     ]}
  end

  defp read_node(%{"plugin" => plugin} = node, path, text, names) when is_binary(plugin) do
    case {Plugins.fetch(plugin), settings(node)} do
      {:error, _settings} ->
        {node,
         [
           error(
             node_line(text, node, path),
             "#{label(node, path)}: unknown plugin #{inspect(plugin)}."
           )
         ]}

      {{:ok, _module}, settings} when is_map(settings) ->
        node =
          node
          |> Map.drop(["configuration"])
          |> Map.put("settings", resolve_names(plugin, settings, names))

        {node, []}

      {{:ok, _module}, _settings} ->
        {node,
         [
           error(
             node_line(text, node, path),
             "#{label(node, path)}: configuration must be a map."
           )
         ]}
    end
  end

  defp read_node(node, path, text, _names) when is_map(node) do
    {node,
     [
       error(
         node_line(text, node, path),
         "#{label(node, path)}: a step names its plugin (plugin: …), a container its type (#{Enum.join(@containers, ", ")})."
       )
     ]}
  end

  defp read_node(node, path, text, _names) do
    {node,
     [
       error(
         key_line(text, hd(String.split(path, "/"))) || 1,
         "#{path}: #{inspect(node)} is not a step."
       )
     ]}
  end

  # A step's settings: the export's `configuration`, or the stored
  # `settings` the importer also reads.
  defp settings(node) do
    case Map.fetch(node, "configuration") do
      {:ok, nil} -> %{}
      {:ok, settings} -> settings
      :error -> Map.get(node, "settings") || %{}
    end
  end

  # The node lists a container holds, as a getter and a setter each.
  defp container_lists(%{"type" => "choice"} = node) do
    branches =
      node
      |> Map.get("branches")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map(fn {_branch, index} ->
        {fn node -> node |> Map.get("branches") |> Enum.at(index) |> steps_of() end,
         fn node, steps ->
           Map.update!(
             node,
             "branches",
             &List.update_at(&1, index, fn b -> Map.put(b, "steps", steps) end)
           )
         end}
      end)

    branches ++ [{&Map.get(&1, "otherwise"), &Map.put(&1, "otherwise", &2)}]
  end

  defp container_lists(%{"type" => "try"} = node) do
    catches =
      node
      |> Map.get("catches")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map(fn {_catch, index} ->
        {fn node -> node |> Map.get("catches") |> Enum.at(index) |> steps_of() end,
         fn node, steps ->
           Map.update!(
             node,
             "catches",
             &List.update_at(&1, index, fn c -> Map.put(c, "steps", steps) end)
           )
         end}
      end)

    [{&Map.get(&1, "steps"), &Map.put(&1, "steps", &2)} | catches]
  end

  defp container_lists(_cache), do: [{&Map.get(&1, "steps"), &Map.put(&1, "steps", &2)}]

  defp steps_of(%{} = part), do: Map.get(part, "steps")
  defp steps_of(_part), do: nil

  # A Call step that names the pipeline it calls: the id of that name,
  # when the step's id is missing or is another pipeline's. The name is
  # the export's, not stored.
  defp resolve_names("call", %{"pipeline_name" => name} = settings, names) do
    settings = Map.delete(settings, "pipeline_name")

    case Map.fetch(names, name) do
      {:ok, id} -> Map.put(settings, "pipeline_id", id)
      :error -> settings
    end
  end

  defp resolve_names("request", settings, _names), do: Map.delete(settings, "proxy_user_name")
  defp resolve_names(_plugin, settings, _names), do: settings

  defp label(%{"id" => id}, _path) when is_binary(id), do: "Step #{id}"
  defp label(_node, path), do: path

  @doc """
  The errors and warnings of a save check (`Pipelines.Validation.validate/2`)
  on the lines of `text` they are about.
  """
  @spec diagnostics(String.t(), map()) :: [diagnostic()]
  def diagnostics(text, %{errors: errors, warnings: warnings}) do
    Enum.map(errors, &error_diagnostic(text, &1)) ++
      Enum.map(warnings, fn warning ->
        %{line: key_line(text, "implementation") || 1, severity: "warning", message: warning}
      end)
  end

  # A script that does not compile is marked on the line of its source the
  # error names, the source's lines counted from the one under `source:`;
  # past its end (an error at the end of the script), on its last line.
  defp error_diagnostic(text, %{node: node, message: message} = error) when is_binary(node) do
    with [_all, head, number, rest] <- Regex.run(@script_line, message),
         {number, ""} <- Integer.parse(number),
         {source, last} <- source_block(text, node) do
      %{
        line: min(source + number, last),
        severity: "error",
        message: "Step #{node}: #{head}#{rest} (line #{number} of the script)"
      }
    else
      _other -> plain_diagnostic(text, error)
    end
  end

  defp error_diagnostic(text, error), do: plain_diagnostic(text, error)

  defp plain_diagnostic(text, error),
    do: %{line: error_line(text, error), severity: "error", message: error_message(error)}

  # The `source:` line of node `id`'s block scalar and the block's last
  # line, or nil: the first such key below the node's `id`, before a line
  # indented no deeper than the node.
  defp source_block(text, id) do
    lines = String.split(text, "\n")

    with start when is_integer(start) <- id_line(text, id) do
      node_indent = indent(Enum.at(lines, start - 1))

      lines
      |> Enum.with_index(1)
      |> Enum.drop(start)
      |> Enum.reduce_while(nil, fn {line, number}, nil ->
        cond do
          String.trim(line) != "" and indent(line) <= node_indent -> {:halt, nil}
          source_key?(line) -> {:halt, {number, block_end(lines, number)}}
          true -> {:cont, nil}
        end
      end)
    end
  end

  defp source_key?(line) do
    case line
         |> String.trim_leading()
         |> String.trim_leading("- ")
         |> String.split(":", parts: 2) do
      ["source", rest] -> Regex.match?(@block_scalar, ":" <> rest)
      _other -> false
    end
  end

  # The last line of the block scalar under the key on line `key`.
  defp block_end(lines, key) do
    key_indent = indent(Enum.at(lines, key - 1))

    lines
    |> Enum.with_index(1)
    |> Enum.drop(key)
    |> Enum.take_while(fn {line, _number} ->
      String.trim(line) == "" or indent(line) > key_indent
    end)
    |> Enum.reject(fn {line, _number} -> String.trim(line) == "" end)
    |> List.last()
    |> case do
      nil -> key
      {_line, number} -> number
    end
  end

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line))

  defp error_line(text, %{node: node} = error) when is_binary(node) do
    id_line(text, node) || key_line(text, error.section || "") || 1
  end

  defp error_line(text, %{field: field}) when is_binary(field), do: key_line(text, field) || 1
  defp error_line(_text, _error), do: 1

  defp error_message(%{node: node, message: message}) when is_binary(node),
    do: "Step #{node}: #{message}"

  defp error_message(%{field: field, message: message}) when is_binary(field),
    do: "#{field}: #{message}"

  defp error_message(%{message: message}), do: message

  defp error(line, message), do: %{line: line, severity: "error", message: message}

  # The line of a node: its `id`, else its list's key.
  defp node_line(text, node, path) do
    (is_binary(node["id"]) && id_line(text, node["id"])) ||
      key_line(text, hd(String.split(path, "/"))) || 1
  end

  @doc "The line (1-based) of the top-level key `key`, or nil."
  @spec key_line(String.t(), String.t()) :: pos_integer() | nil
  def key_line(text, key) do
    line_of(text, fn line ->
      case String.split(line, ":", parts: 2) do
        [name, _rest] -> String.trim_trailing(name) == key
        _no_colon -> false
      end
    end)
  end

  @doc "The line (1-based) of a node's `id: <id>`, at any depth, or nil."
  @spec id_line(String.t(), String.t()) :: pos_integer() | nil
  def id_line(text, id) do
    line_of(text, fn line ->
      line = line |> String.trim_leading() |> String.trim_leading("-") |> String.trim_leading()

      case String.split(line, ":", parts: 2) do
        [name, value] -> String.trim_trailing(name) == "id" and id_value(value) == id
        _no_colon -> false
      end
    end)
  end

  # An `id:` value as written: a trailing comment dropped, quotes taken off.
  defp id_value(value) do
    value = value |> String.split(" #", parts: 2) |> hd() |> String.trim()

    case value do
      <<q, rest::binary>> when q in [?", ?'] -> String.trim_trailing(rest, <<q>>)
      plain -> plain
    end
  end

  # The line's text, untouched: a top-level key starts at its first column.
  defp line_of(text, match?) do
    text
    |> String.split("\n")
    |> Enum.find_index(match?)
    |> case do
      nil -> nil
      index -> index + 1
    end
  end
end
