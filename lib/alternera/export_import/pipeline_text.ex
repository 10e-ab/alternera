defmodule Alternera.ExportImport.PipelineText do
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
      that is neither a step of a known plugin nor a container, a key a
      step does not have, which a save would drop) is refused
      with the line it is on, and nothing is read.
    * `diagnostics/2` places a save check's errors and warnings
      (`Pipelines.Validation`) on the lines they are about: a node's on the
      line of its `id`, a field's on its key.

  Comments and the order the user wrote the keys in do not survive a read:
  the pipeline is stored as data, not as text.
  """

  alias Alternera.ExportImport.Exporter
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepKinds
  alias Alternera.YamlText

  @fields ~w(name description enabled private host_pattern conditions priority deadline_ms
             body_max_bytes over_limit failure_log_level request_body_index response_body_index
             access_groups access_proxy_users access_scopes labels parameters context)
  @collections ~w(conditions access_groups access_proxy_users access_scopes labels parameters context)
  @containers ~w(choice try around)
  # The keys an around keeps, its settings under `configuration`.
  @around_keys ~w(id type plugin description enabled configuration settings steps)

  # The keys a step keeps (`Pipelines.Step.normalize/1`), with the
  # export's `configuration` for its settings. A save drops any other
  # without a word, so a setting written beside `configuration` instead of
  # under it would leave the step empty: the text refuses it.
  @step_keys ~w(id plugin configuration settings description enabled on_error timeout_ms)
  # A step stored under its type (`Node.typed_steps/0`).
  @typed_step_keys ~w(id type configuration settings description enabled on_error timeout_ms)

  # A Script step's compile error, which names the line of its source.
  @script_line ~r/\A(.*does not compile: )line (\d+): (.*)\z/s

  @type diagnostic :: %{line: pos_integer(), severity: String.t(), message: String.t()}

  @doc """
  The pipeline as text. `names` maps the ids of the pipelines its Call
  steps call to their names. A step's proxy user (`proxy_user_name`) and
  the access block's (`access_proxy_user_names`) carry their display
  names, read from the pipeline's tenant, for the reader: `parse/2` drops
  them, the id is what a save keeps. `users` gives those names (id =>
  display name) for a caller that keeps them; without it they are read.
  """
  @spec render(map(), %{String.t() => String.t()}, %{String.t() => String.t()} | nil) ::
          String.t()
  def render(pipeline, names \\ %{}, users \\ nil) when is_map(pipeline) do
    users = users || Exporter.proxy_user_names_of([pipeline])

    pipeline
    |> Map.take(Enum.map(@fields ++ Flow.names(), &String.to_existing_atom/1))
    |> fail_written_out()
    # No id: the export's tests are read by it, and the text has none.
    |> Map.put(:id, nil)
    |> Exporter.export_pipeline(names, users)
    |> Map.drop(~w(format_version resource_type id tests))
    |> Map.reject(fn {key, value} ->
      is_nil(value) or (key in @collections and value in [[], %{}])
    end)
    |> Exporter.pipeline_yaml()
    |> String.replace_prefix("---\n", "")
  end

  # A stored step that fails stores no `on_error`, and one typed without it
  # starts with its plugin's own (`Plugins.Configuration.StepDefaults`):
  # for a plugin that continues on its own (Set) the text says `fail`, or
  # it would read as the plugin's own.
  defp fail_written_out(pipeline) do
    Enum.reduce(Flow.keys(), pipeline, fn key, acc ->
      case Map.get(acc, key) do
        nodes when is_list(nodes) ->
          Map.put(acc, key, Node.map_tree(nodes, key, fn node, _path -> write_fail(node) end))

        _none ->
          acc
      end
    end)
  end

  defp write_fail(node) when is_map(node) do
    with :step <- Node.type(node),
         kind when is_binary(kind) <- Node.step_kind(node),
         nil <- Map.get(node, "on_error", Map.get(node, :on_error)),
         "continue" <- Step.initial_policy(kind) do
      Map.put(node, "on_error", "fail")
    else
      _other -> node
    end
  end

  defp write_fail(node), do: node

  @doc """
  What saving `fields` (a text read by `parse/2`) over `stored` removes
  from it, one line per list: the nodes of a section whose ids the text no
  longer has (`implementation: upstream (upstream)`), the parameters and
  context names, the label keys and the access entries it drops, and the
  conditions when the text has none left. A list the text leaves out is
  read as empty and saved empty, so a text that forgot a list removes it
  whole without a save check saying so: `check_pipeline_text` reports
  these (a model was handed a pipeline's text without its
  `implementation`, which `check_pipeline_text` passed).
  """
  @spec removals(map(), map()) :: [String.t()]
  def removals(stored, fields) when is_map(stored) and is_map(fields) do
    sections =
      for key <- Flow.keys(),
          name = Atom.to_string(key),
          kept = node_ids(Map.get(fields, name) || []),
          gone = Enum.reject(nodes(Flow.get(stored, key)), &(elem(&1, 0) in kept)),
          gone != [],
          do: "#{name}: " <> Enum.map_join(gone, ", ", &elem(&1, 1))

    sections ++
      Enum.flat_map(@collections, fn name ->
        collection_removal(name, stored_field(stored, name), Map.get(fields, name))
      end)
  end

  defp stored_field(stored, name), do: Map.get(stored, String.to_existing_atom(name))

  # Each node with an id, at any depth, as `{id, "id (plugin or type)"}`.
  defp nodes(list) when is_list(list) do
    for {node, _path} <- Node.flatten(list, ""), id = Node.id(node), is_binary(id) do
      kind = Node.step_kind(node) || Node.type(node)
      {id, "#{id} (#{kind})"}
    end
  end

  defp nodes(_other), do: []

  defp node_ids(list), do: list |> nodes() |> Enum.map(&elem(&1, 0))

  defp collection_removal("conditions", [_ | _] = stored, new) when new in [nil, []],
    do: ["conditions: all #{length(stored)}"]

  defp collection_removal(name, [_ | _] = stored, new) when name in ~w(parameters context) do
    kept = Enum.map(new || [], &entry_name/1)

    case stored |> Enum.map(&entry_name/1) |> Enum.reject(&(&1 in kept)) do
      [] -> []
      gone -> ["#{name}: " <> Enum.join(gone, ", ")]
    end
  end

  defp collection_removal("labels", stored, new) when is_map(stored) and map_size(stored) > 0 do
    case Map.keys(stored) -- Map.keys(new || %{}) do
      [] -> []
      gone -> ["labels: " <> Enum.join(Enum.sort(gone), ", ")]
    end
  end

  defp collection_removal("access_" <> _ = name, [_ | _] = stored, new) do
    case Enum.map(stored, &to_string/1) -- Enum.map(new || [], &to_string/1) do
      [] -> []
      gone -> ["#{name}: " <> Enum.join(gone, ", ")]
    end
  end

  defp collection_removal(_name, _stored, _new), do: []

  defp entry_name(entry) when is_map(entry),
    do: to_string(entry["name"] || entry[:name] || inspect(entry))

  defp entry_name(entry), do: to_string(entry)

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

  defp read_yaml(text),
    do: YamlText.read(text, noun: "pipeline", example: "name: …, before: […], …")

  # `access_proxy_user_names` is the text's, for the reader (`render/2`):
  # known, and not kept.
  defp known_fields(data, text),
    do:
      YamlText.unknown_fields(
        data,
        text,
        @fields ++ Flow.names() ++ ["access_proxy_user_names"],
        "pipeline"
      )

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
    case read_around(node, path, text) do
      {:ok, node} -> read_lists(node, path, text, names)
      {:error, errors} -> {node, errors}
    end
  end

  defp read_node(%{"type" => type} = node, path, text, names) when is_binary(type) do
    if type in Node.typed_steps() do
      read_step(node, type, path, text, names)
    else
      {node,
       [
         error(
           node_line(text, node, path),
           "#{label(node, path)}: unknown type #{inspect(type)} " <>
             "(#{Enum.join(@containers ++ Node.typed_steps(), ", ")})."
         )
       ]}
    end
  end

  defp read_node(%{"plugin" => plugin} = node, path, text, names) when is_binary(plugin) do
    if plugin in Node.typed_steps() do
      {node,
       [
         error(
           node_line(text, node, path),
           "#{label(node, path)}: #{plugin} is not a plugin: write it as type: #{plugin}."
         )
       ]}
    else
      read_step(node, plugin, path, text, names)
    end
  end

  defp read_node(node, path, text, _names) when is_map(node) do
    {node,
     [
       error(
         node_line(text, node, path),
         "#{label(node, path)}: a step names its plugin (plugin: …), or its type " <>
           "(#{Enum.join(Node.typed_steps(), ", ")}); a container its type (#{Enum.join(@containers, ", ")})."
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

  defp read_lists(node, path, text, names) do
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

  # An around's settings are its `configuration`, as a step's are.
  defp read_around(%{"type" => "around"} = node, path, text) do
    case {settings(node), unknown_keys(node, @around_keys)} do
      {settings, []} when is_map(settings) ->
        {:ok, node |> Map.delete("configuration") |> Map.put("settings", settings)}

      {_settings, [_ | _] = unknown} ->
        {:error,
         [
           error(
             node_line(text, node, path),
             "#{label(node, path)}: #{Enum.join(unknown, ", ")} is not a key of an around " <>
               "(#{Enum.join(@around_keys -- ["settings"], ", ")}); " <>
               "the plugin's settings go under configuration."
           )
         ]}

      {_settings, []} ->
        {:error,
         [
           error(
             node_line(text, node, path),
             "#{label(node, path)}: configuration must be a map."
           )
         ]}
    end
  end

  defp read_around(node, _path, _text), do: {:ok, node}

  defp read_step(node, kind, path, text, names) do
    case {StepKinds.fetch(kind), settings(node)} do
      {:error, _settings} ->
        {node,
         [
           error(
             node_line(text, node, path),
             "#{label(node, path)}: unknown plugin #{inspect(kind)}."
           )
         ]}

      {{:ok, _module}, settings} when is_map(settings) ->
        case unknown_keys(node, step_keys(node, kind)) do
          [] ->
            node
            |> Map.drop(["configuration"])
            |> put_step_settings(kind, resolve_names(kind, settings, names))
            |> read_inline(path, text, names)

          unknown ->
            {node,
             [
               error(
                 node_line(text, node, path),
                 "#{label(node, path)}: #{Enum.join(unknown, ", ")} is not a key of a step " <>
                   "(#{Enum.join(step_keys(node, kind) -- ["settings"], ", ")}); " <>
                   "the plugin's settings go under configuration."
               )
             ]}
        end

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

  # A pivot has no settings.
  defp put_step_settings(node, kind, _settings) when kind in ["continue", "upstream"],
    do: Map.delete(node, "settings")

  defp put_step_settings(node, _kind, settings), do: Map.put(node, "settings", settings)

  defp unknown_keys(node, allowed),
    do: node |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort()

  defp step_keys(%{"type" => type}, _kind) do
    if Node.inline_scope_kind?(type),
      do: @typed_step_keys ++ ["steps"],
      else: @typed_step_keys -- ["configuration", "settings"]
  end

  defp step_keys(_node, _plugin), do: @step_keys

  # What an inline For each or Async holds is read as any list of nodes.
  defp read_inline(%{"type" => type, "steps" => steps} = node, path, text, names) do
    cond do
      not Node.inline_scope_kind?(type) ->
        {node, []}

      is_list(steps) ->
        {steps, found} = read_nodes(steps, path, text, names)
        {Map.put(node, "steps", steps), found}

      true ->
        {node, [error(node_line(text, node, path), "#{path}: steps must be a list.")]}
    end
  end

  defp read_inline(node, _path, _text, _names), do: {node, []}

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

  defp container_lists(_around), do: [{&Map.get(&1, "steps"), &Map.put(&1, "steps", &2)}]

  defp steps_of(%{} = part), do: Map.get(part, "steps")
  defp steps_of(_part), do: nil

  # A step that names the pipeline it runs: the id of that name, when the
  # step's id is missing or is another pipeline's. The names (and the
  # proxy user name of an Async step or any proxy-user plugin's step) are
  # the text's, not stored: the id is what a save keeps.
  defp resolve_names(plugin, settings, names) do
    settings
    |> resolve_pipeline_name(plugin in Node.pipeline_steps(), names)
    |> drop_proxy_user_name(plugin)
  end

  # The plugin list is read only for a step that writes a name, not for
  # every step of the text.
  defp drop_proxy_user_name(%{"proxy_user_name" => _} = settings, plugin) do
    if plugin in ["request", "async"] or plugin in PluginRegistry.proxy_user_plugin_ids(),
      do: Map.delete(settings, "proxy_user_name"),
      else: settings
  end

  defp drop_proxy_user_name(settings, _plugin), do: settings

  defp resolve_pipeline_name(%{"pipeline_name" => name} = settings, true, names) do
    settings = Map.delete(settings, "pipeline_name")

    case Map.fetch(names, name) do
      {:ok, id} -> Map.put(settings, "pipeline_id", id)
      :error -> settings
    end
  end

  defp resolve_pipeline_name(settings, _pipeline_step?, _names), do: settings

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
        %{line: warning_line(text, warning), severity: "warning", message: warning}
      end)
  end

  # A warning about one step ("Step <id>: …") on that step's line; one
  # about the name, the description or the labels (a convention's,
  # "name: …") on that key; any other on the Implementation key, which
  # most of them are about.
  defp warning_line(text, warning) do
    with [_all, id] <- Regex.run(~r/^Step (\S+):/, warning),
         line when is_integer(line) <- id_line(text, id) do
      line
    else
      _other ->
        with [_all, key] <- Regex.run(~r/^(name|description|labels): /, warning),
             line when is_integer(line) <- key_line(text, key) do
          line
        else
          _other -> key_line(text, "implementation") || 1
        end
    end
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
      ["source", rest] -> YamlText.block_scalar?(":" <> rest)
      _other -> false
    end
  end

  defp block_end(lines, key), do: YamlText.block_end(lines, key)

  defp indent(line), do: YamlText.indent(line)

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

  defp error(line, message), do: YamlText.error(line, message)

  # The line of a node: its `id`, else its list's key.
  defp node_line(text, node, path) do
    (is_binary(node["id"]) && id_line(text, node["id"])) ||
      key_line(text, hd(String.split(path, "/"))) || 1
  end

  @doc """
  The line (1-based) of an editing session's place (`{node, field}`, as
  `Editing.Session.focus/4` names it), or nil where the text does not show
  it: a pipeline field's key, a step's field under the step (its settings
  are its `configuration`), the step's `id` for the rest of it.
  """
  @spec place_line(String.t(), {String.t() | nil, String.t() | nil}) :: pos_integer() | nil
  def place_line(_text, {nil, _field}), do: nil
  def place_line(text, {"meta", nil}), do: key_line(text, "name")
  def place_line(text, {"meta", field}), do: key_line(text, field)
  def place_line(text, {"labels", _key}), do: key_line(text, "labels")
  def place_line(text, {"match", _field}), do: key_line(text, "conditions")

  def place_line(text, {node, field}) do
    case id_line(text, node) do
      nil -> key_line(text, node)
      line -> field_line(text, line, field) || line
    end
  end

  defp field_line(_text, _line, field) when field in [nil, "step_id"], do: nil

  defp field_line(text, start, field) do
    key = if field == "settings", do: "configuration", else: field
    lines = String.split(text, "\n")
    node_indent = indent(Enum.at(lines, start - 1))

    lines
    |> Enum.with_index(1)
    |> Enum.drop(start)
    |> Enum.reduce_while(nil, fn {line, number}, nil ->
      cond do
        String.trim(line) != "" and indent(line) <= node_indent -> {:halt, nil}
        match?([^key, _rest], key_of(line)) -> {:halt, number}
        true -> {:cont, nil}
      end
    end)
  end

  defp key_of(line) do
    line |> String.trim_leading() |> String.trim_leading("- ") |> String.split(":", parts: 2)
  end

  @doc "The line (1-based) of the top-level key `key`, or nil."
  @spec key_line(String.t(), String.t()) :: pos_integer() | nil
  defdelegate key_line(text, key), to: YamlText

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

  defp line_of(text, match?), do: YamlText.line_of(text, match?)
end
