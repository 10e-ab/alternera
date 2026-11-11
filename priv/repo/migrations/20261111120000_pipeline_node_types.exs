defmodule AlterneraProxy.Repo.Migrations.PipelineNodeTypes do
  @moduledoc """
  Rewrites every stored pipeline definition in the node forms of step 10b
  (`Pipelines.Node`):

    * a cache, throttle or circuit breaker container becomes an `around`
      container naming its plugin, its settings under `"settings"`:
      `%{"type" => "cache", "key" => k, "steps" => s}` →
      `%{"type" => "around", "plugin" => "response_cache", "settings" =>
      %{"key" => k}, "steps" => s}` (`throttle` and `circuit_breaker`
      keep their names as the plugin). A cache's `"disabled" => true`
      becomes `"enabled" => false`;
    * a For each becomes a node of its own type: `%{"plugin" =>
      "for_each", "settings" => s}` → `%{"type" => "for_each", "settings"
      => s}`. The `"inline"` flag goes: a loop with `"inline" => true`
      keeps its `"steps"`, which now make it inline. A loop with steps and
      no flag (an editor's parked list) drops them in a stored pipeline
      and keeps them under `"parked_steps"` in a draft, where the editor
      still offers them back;
    * the pivots become nodes of their own type, with no plugin and no
      settings: `%{"plugin" => "continue", "settings" => %{}}` →
      `%{"type" => "continue"}`, Upstream alike.

  Every other key of a node (`id`, `description`, `enabled`, `on_error`,
  `timeout_ms`, a draft's `_eid`) is kept, and nodes are rewritten at
  every depth: branches, otherwise, a try's steps and catches, a
  container's and a loop's steps.

  The stores: the four sections of `pipelines`; the sections in every
  `pipelines_versions.changes` (the legacy `on_receive` and `on_send`
  included), which a release's revisions are read from; the document of
  every pipeline draft (`editing_drafts`, kind `pipeline`; its log names
  nodes by id only); and each recipe's `pipeline_text`
  (`pipeline_recipes`), whose YAML is rewritten line by line so its
  comments and layout stay. Compiled pipeline modules embed prepared
  steps, so they are deleted with their status rows, and proxy-user pins
  to a compiled version are cleared, as migration `20261017072526` did.

  The conversion is written out here, not called, so a later change to
  `Pipelines.Node` does not change what this migration did. It is
  idempotent: a node already in the new form is left as it is. Assistant
  context overrides are free text and are not rewritten; one that names
  an old form is logged.

  A recipe's text is rewritten by pattern, so each rewrite is checked:
  the new text must parse and hold what the old one does, converted as a
  stored pipeline is. A recipe whose rewrite fails the check is left as
  it was, and its id is logged for a hand fix.

  `down` writes the old forms back (a parked list returns under
  `"steps"` with no flag), except in recipe texts, which keep the new
  forms: the old code cannot import such a recipe until it is rewritten
  by hand. A cache's `"enabled" => false` stays, which the old forms
  read as well as `"disabled"`.
  """

  use Ecto.Migration

  require Logger

  @sections ~w(before implementation after on_error)
  @version_keys ~w(before implementation after on_error on_receive on_send)
  @around %{
    "cache" => "response_cache",
    "throttle" => "throttle",
    "circuit_breaker" => "circuit_breaker"
  }
  @pivots ~w(continue upstream)
  @batch_size 500
  @own_keys ~w(id type description enabled steps)

  def up do
    run(repo(), :up)
    clear_compiled()
  end

  def down do
    run(repo(), :down)
    clear_compiled()
  end

  @doc """
  Rewrites every store in `direction` (a test runs it too), reading
  `:batch_size` rows at a time (500). Returns the counts.
  """
  def run(repo, direction, opts \\ []) do
    size = Keyword.get(opts, :batch_size, @batch_size)

    counts = %{
      pipelines: convert_pipelines(repo, direction, size),
      versions: convert_versions(repo, direction, size),
      drafts: convert_drafts(repo, direction, size),
      recipes: convert_recipes(repo, direction, size)
    }

    warn_overrides(repo)
    Logger.info("Pipeline node types (#{direction}): rewrote #{inspect(counts)}")
    counts
  end

  ## The stores

  defp convert_pipelines(repo, direction, size) do
    columns = Enum.map_join(@sections, ", ", &~s("#{&1}"))

    in_batches(repo, size, "pipelines", columns, "TRUE", fn [id | lists] ->
      converted = Enum.map(lists, &nodes(&1, direction, :stored))

      if converted != lists do
        sets =
          @sections
          |> Enum.with_index(1)
          |> Enum.map_join(", ", fn {s, i} -> ~s("#{s}" = $#{i}) end)

        repo.query!("UPDATE pipelines SET #{sets} WHERE id = $5", converted ++ [id])
        true
      end
    end)
  end

  defp convert_versions(repo, direction, size) do
    in_batches(repo, size, "pipelines_versions", "changes", "changes IS NOT NULL", fn [
                                                                                        id,
                                                                                        changes
                                                                                      ] ->
      converted =
        Enum.reduce(@version_keys, changes, fn key, acc ->
          case acc do
            %{^key => list} when is_list(list) ->
              Map.put(acc, key, nodes(list, direction, :stored))

            _other ->
              acc
          end
        end)

      if converted != changes do
        repo.query!("UPDATE pipelines_versions SET changes = $1 WHERE id = $2", [converted, id])
        true
      end
    end)
  end

  defp convert_drafts(repo, direction, size) do
    in_batches(repo, size, "editing_drafts", "document", "kind = 'pipeline'", fn [id, document] ->
      converted =
        Enum.reduce(@sections, document, fn key, acc ->
          case acc do
            %{^key => list} when is_list(list) ->
              Map.put(acc, key, nodes(list, direction, :draft))

            _other ->
              acc
          end
        end)

      if converted != document do
        repo.query!("UPDATE editing_drafts SET document = $1 WHERE id = $2", [converted, id])
        true
      end
    end)
  end

  defp convert_recipes(repo, direction, size) do
    in_batches(repo, size, "pipeline_recipes", "pipeline_text", "TRUE", fn [id, text] ->
      converted = text(text, direction)

      cond do
        converted == text ->
          false

        not same_pipeline?(text, converted) ->
          Logger.warning(
            "Pipeline recipe #{uuid(id)}: rewriting its text would change what it holds, " <>
              "so it was left in the old forms; rewrite it by hand"
          )

          false

        true ->
          repo.query!("UPDATE pipeline_recipes SET pipeline_text = $1 WHERE id = $2", [
            converted,
            id
          ])

          Logger.info("Pipeline recipe #{uuid(id)}: text rewritten in the new node forms")
          true
      end
    end)
  end

  # Whether `new` parses and holds what `old` does, converted as a stored
  # pipeline is: the check on a text rewritten by pattern.
  defp same_pipeline?(old, new) do
    with {:ok, %{} = before} <- read_yaml(old),
         {:ok, %{} = later} <- read_yaml(new) do
      converted =
        Enum.reduce(@sections, comparable(before), fn key, doc ->
          case doc do
            %{^key => list} when is_list(list) ->
              Map.put(doc, key, list |> nodes(:up, :stored) |> comparable())

            _other ->
              doc
          end
        end)

      converted == comparable(later)
    else
      _unreadable -> false
    end
  end

  defp read_yaml(text) do
    case YamlElixir.read_from_string(text) do
      {:ok, doc} ->
        {:ok, doc}

      {:error, error} ->
        Logger.warning("Pipeline recipe text does not parse: #{inspect(error)}")
        :error
    end
  end

  # The text's `configuration` as the stored `settings`, and no empty
  # settings: what the conversion writes out and the text leaves out.
  defp comparable(%{} = map) do
    map
    |> Enum.map(fn
      {"configuration", value} -> {"settings", comparable(value)}
      {key, value} -> {key, comparable(value)}
    end)
    |> Enum.reject(fn {key, value} -> key == "settings" and value == %{} end)
    |> Map.new()
  end

  defp comparable(list) when is_list(list), do: Enum.map(list, &comparable/1)
  defp comparable(other), do: other

  defp uuid(<<_::128>> = id), do: Ecto.UUID.load!(id)
  defp uuid(id), do: inspect(id)

  # The rows of `table` matching `where`, a batch at a time in id order,
  # so that no store is held in memory whole; `fun` says whether it
  # rewrote a row, and the rewritten rows are counted.
  defp in_batches(repo, size, table, columns, where, fun, after_id \\ nil, count \\ 0) do
    {condition, params} =
      if after_id == nil, do: {where, []}, else: {"(#{where}) AND id > $1", [after_id]}

    %{rows: rows} =
      repo.query!(
        "SELECT id, #{columns} FROM #{table} WHERE #{condition} ORDER BY id LIMIT #{size}",
        params
      )

    count = count + Enum.count(rows, fun)

    case List.last(rows) do
      [last_id | _columns] when length(rows) == size ->
        in_batches(repo, size, table, columns, where, fun, last_id, count)

      _last ->
        count
    end
  end

  # The overrides are prose the assistant reads; rewriting it by pattern
  # could change what it says. One that shows an old form is named.
  defp warn_overrides(repo) do
    case repo.query("SELECT to_regclass('assistant_context_overrides') IS NOT NULL") do
      {:ok, %{rows: [[true]]}} ->
        %{rows: rows} =
          repo.query!("""
          SELECT id::text FROM assistant_context_overrides
           WHERE text ~ '"plugin": ?"(continue|upstream|for_each)"|"type": ?"(cache|throttle|circuit_breaker)"|"inline": ?true|plugin: (continue|upstream|for_each)|type: (cache|throttle|circuit_breaker)'
          """)

        for [id] <- rows do
          Logger.warning(
            "Assistant context override #{id} shows a pipeline node in the old form; " <>
              "it is free text and was left as it is"
          )
        end

      {:ok, _none} ->
        :ok

      {:error, error} ->
        Logger.error("Could not read the assistant context overrides: #{inspect(error)}")
    end
  end

  defp clear_compiled do
    execute "DELETE FROM compiled_pipeline_modules"
    execute "DELETE FROM pipeline_compilation_status"

    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end

  ## The nodes

  @doc "A list of nodes in the new form (`:up`) or the old (`:down`); `place` `:stored` or `:draft`."
  def nodes(list, direction, place) when is_list(list),
    do: Enum.map(list, &node(&1, direction, place))

  def nodes(other, _direction, _place), do: other

  defp node(%{"type" => type} = node, :up, place) when is_map_key(@around, type) do
    {own, settings} = Map.split(node, Enum.filter(Map.keys(node), &own_key?/1))
    {disabled, settings} = Map.pop(settings, "disabled")

    own
    |> Map.merge(%{"type" => "around", "plugin" => @around[type], "settings" => settings})
    |> then(&if(disabled == true, do: Map.put(&1, "enabled", false), else: &1))
    |> children(:up, place)
  end

  defp node(%{"type" => "around", "plugin" => plugin} = node, :down, place) do
    type = Enum.find_value(@around, "cache", fn {type, p} -> if p == plugin, do: type end)
    {settings, own} = Map.pop(node, "settings")

    own
    |> Map.delete("plugin")
    |> Map.merge(if is_map(settings), do: settings, else: %{})
    |> Map.put("type", type)
    |> children(:down, place)
  end

  defp node(%{"plugin" => pivot} = node, :up, _place) when pivot in @pivots do
    node |> Map.drop(["plugin", "settings"]) |> Map.put("type", pivot)
  end

  defp node(%{"type" => pivot} = node, :down, _place) when pivot in @pivots do
    node |> Map.delete("type") |> Map.merge(%{"plugin" => pivot, "settings" => %{}})
  end

  defp node(%{"plugin" => "for_each"} = node, :up, place) do
    settings = if is_map(node["settings"]), do: node["settings"], else: %{}
    {inline, settings} = Map.pop(settings, "inline")
    steps = node["steps"]

    loop =
      node
      |> Map.drop(["plugin", "steps"])
      |> Map.merge(%{"type" => "for_each", "settings" => settings})

    cond do
      not is_list(steps) -> loop
      inline == true -> Map.put(loop, "steps", nodes(steps, :up, place))
      place == :draft -> Map.put(loop, "parked_steps", nodes(steps, :up, place))
      true -> loop
    end
  end

  # Already in the new form: its lists are rewritten, a parked one too.
  defp node(%{"type" => "for_each"} = node, :up, place) do
    node
    |> update_list("steps", :up, place)
    |> update_list("parked_steps", :up, place)
  end

  defp node(%{"type" => "for_each"} = node, :down, place) do
    settings = if is_map(node["settings"]), do: node["settings"], else: %{}

    {settings, steps} =
      case node do
        %{"steps" => steps} when is_list(steps) -> {Map.put(settings, "inline", true), steps}
        %{"parked_steps" => steps} when is_list(steps) -> {settings, steps}
        _none -> {settings, nil}
      end

    node
    |> Map.drop(["type", "steps", "parked_steps"])
    |> Map.merge(%{"plugin" => "for_each", "settings" => settings})
    |> then(&if(is_list(steps), do: Map.put(&1, "steps", nodes(steps, :down, place)), else: &1))
  end

  defp node(%{} = node, direction, place), do: children(node, direction, place)
  defp node(other, _direction, _place), do: other

  defp own_key?("_" <> _), do: true
  defp own_key?(key), do: key in @own_keys

  # A node's child lists, rewritten.
  defp children(node, direction, place) do
    node
    |> update_list("steps", direction, place)
    |> update_list("otherwise", direction, place)
    |> update_parts("branches", direction, place)
    |> update_parts("catches", direction, place)
  end

  defp update_list(node, key, direction, place) do
    case node do
      %{^key => list} when is_list(list) -> Map.put(node, key, nodes(list, direction, place))
      _other -> node
    end
  end

  defp update_parts(node, key, direction, place) do
    case node do
      %{^key => parts} when is_list(parts) ->
        Map.put(node, key, Enum.map(parts, &update_list(&1, "steps", direction, place)))

      _other ->
        node
    end
  end

  ## The YAML text of a recipe

  @doc "A pipeline's YAML text with its nodes in the new form (`:up`); `:down` leaves it."
  def text(text, :down), do: text

  def text(text, :up) when is_binary(text) do
    text
    |> String.split("\n")
    |> yaml_lines()
    |> Enum.join("\n")
  end

  def text(other, _direction), do: other

  defp yaml_lines(lines), do: yaml_lines(lines, [])

  defp yaml_lines([], acc), do: Enum.reverse(acc)

  defp yaml_lines([line | rest], acc) do
    cond do
      match = Regex.run(~r/^(\s*)(- )?plugin: (upstream|continue|for_each)(\s*)$/, line) ->
        [_, indent, dash, kind, tail] = match
        line = "#{indent}#{dash}type: #{kind}#{tail}"
        column = String.length(indent) + String.length(dash)

        # The whole item, its keys above this line too: YAML keeps no order.
        {before, item_start} = item_start(acc, column, dash)
        {item_rest, after_item} = item_end(rest, column)
        item = item_start ++ [line | item_rest]

        [first | more] =
          if kind in @pivots,
            do: drop_empty_configuration(item, column),
            else: loop_item(item, column)

        # The item's own lines are scanned again for the nodes inside it.
        yaml_lines(more ++ after_item, [first | before])

      match = Regex.run(~r/^(\s*)(- )?type: (cache|throttle|circuit_breaker)\s*$/, line) ->
        [_, indent, dash, type] = match
        column = String.length(indent) + String.length(dash)
        {before, item_start} = item_start(acc, column, dash)
        {item_rest, after_item} = item_end(rest, column)
        item = item_start ++ [line | item_rest]
        rewritten = around_item(item, column, type)
        # The item's own lines are scanned again for the nodes inside it.
        yaml_lines(tl(rewritten) ++ after_item, [hd(rewritten) | before])

      true ->
        yaml_lines(rest, [line | acc])
    end
  end

  # An Upstream's or Continue's `configuration: {}` among its keys goes.
  defp drop_empty_configuration(item, column) do
    empty =
      for {line, i} <- Enum.with_index(item),
          item_key(line, column) == "configuration",
          Regex.match?(~r/:\s*\{\}\s*$/, line),
          do: i

    remove_lines(item, empty, column)
  end

  # A For each item's `inline` setting goes, at whatever indentation its
  # configuration has, or written inline as `{inline: true, …}`. Its
  # `steps:` stay when it was `inline: true` and go otherwise, as the
  # stored form did not keep parked steps; a configuration left with
  # nothing in it goes too.
  defp loop_item(item, column) do
    {inline, item, emptied} = take_inline(item, column)

    parked =
      case {inline, block(item, "steps", column)} do
        {"true", _block} -> []
        {_parked, {at, children}} -> [at | children]
        {_parked, nil} -> []
      end

    remove_lines(item, parked ++ emptied, column)
  end

  # The `inline` value and the item without it, with the indices of a
  # configuration it left empty.
  defp take_inline(item, column) do
    case block(item, "configuration", column) do
      nil ->
        {nil, item, []}

      {at, []} ->
        flow_inline(item, at)

      {at, children} ->
        depth =
          children
          |> Enum.map(&Enum.at(item, &1))
          |> Enum.reject(&blank?/1)
          |> Enum.map(&indentation/1)
          |> Enum.min(fn -> nil end)

        found =
          Enum.find_value(children, fn i ->
            line = Enum.at(item, i)

            case Regex.run(~r/^\s*inline:\s*(\S+)\s*$/, line) do
              [_, value] -> if indentation(line) == depth, do: {value, i}
              nil -> nil
            end
          end)

        case found do
          nil ->
            {nil, item, []}

          {value, i} ->
            rest = Enum.reject(children, &(&1 == i or blank?(Enum.at(item, &1))))
            emptied = if rest == [], do: [at | children], else: [i]
            {value, item, emptied}
        end
    end
  end

  # `configuration: {inline: true, each: …}` on one line.
  defp flow_inline(item, at) do
    line = Enum.at(item, at)

    case Regex.run(~r/\binline:\s*(\w+)\s*,?\s*/, line) do
      [whole, value] ->
        line =
          line
          |> String.replace(whole, "", global: false)
          |> String.replace(~r/,\s*\}/, "}")

        {value, List.replace_at(item, at, line), []}

      nil ->
        {nil, item, []}
    end
  end

  # The index of the item's `key` line and of the lines nested under it.
  defp block(item, key, column) do
    indexed = Enum.with_index(item)

    case Enum.find(indexed, fn {line, _i} -> item_key(line, column) == key end) do
      nil ->
        nil

      {_line, at} ->
        children =
          indexed
          |> Enum.drop(at + 1)
          |> Enum.take_while(fn {line, _i} -> blank?(line) or indentation(line) > column end)
          |> Enum.map(&elem(&1, 1))

        {at, children}
    end
  end

  # The key a line of an item at `column` names, or nil.
  defp item_key(line, column) do
    case Regex.run(~r/^(\s*)(- )?([A-Za-z_]+):/, line) do
      [_, indent, dash, key] ->
        if String.length(indent) + String.length(dash) == column, do: key

      nil ->
        nil
    end
  end

  # The item without the lines at `indices`. When its first line goes, the
  # `- ` that starts the item moves to the first line left.
  defp remove_lines(item, [], _column), do: item

  defp remove_lines([first | _] = item, indices, column) do
    kept = for {line, i} <- Enum.with_index(item), i not in indices, do: line
    dashed? = 0 in indices and String.slice(first, column - 2, 2) == "- "

    case kept do
      [next | more] when dashed? ->
        [String.slice(first, 0, column) <> String.slice(next, column..-1//1) | more]

      [] when dashed? ->
        [String.slice(first, 0, column) <> "{}"]

      kept ->
        kept
    end
  end

  defp blank?(line), do: String.trim(line) == ""

  # The item's lines above the type line (`acc` holds them reversed): from
  # its `- ` line at `column - 2` down.
  defp item_start(acc, _column, "- "), do: {acc, []}

  defp item_start(acc, column, _dash) do
    {above, rest} =
      Enum.split_while(acc, fn line ->
        not (String.slice(line, column - 2, 2) == "- " and indentation(line) == column - 2)
      end)

    case rest do
      [dash_line | before] -> {before, [dash_line | Enum.reverse(above)]}
      [] -> {acc, []}
    end
  end

  # The item's lines below the type line, and what follows the item.
  defp item_end(lines, column) do
    index =
      lines
      |> Enum.with_index()
      |> Enum.find_value(length(lines), fn {line, i} ->
        cond do
          String.trim(line) == "" ->
            next = Enum.find(Enum.drop(lines, i + 1), &(String.trim(&1) != ""))
            if next == nil or indentation(next) < column, do: i

          indentation(line) < column ->
            i

          indentation(line) == column - 2 and String.starts_with?(String.trim_leading(line), "- ") ->
            i

          true ->
            nil
        end
      end)

    Enum.split(lines, index)
  end

  # An item's lines as an around container: its own keys as they were,
  # the rest under `configuration:` where the first of them stood.
  defp around_item([first | _] = item, column, type) do
    dash? = String.slice(first, column - 2, 2) == "- "

    groups =
      Enum.reduce(item, [], fn line, groups ->
        case Regex.run(~r/^\s*(?:- )?([A-Za-z_]+):/, line) do
          [_, key] when is_binary(key) ->
            if key_column(line) == column,
              do: [{key, [String.slice(line, column..-1//1)]} | groups],
              else: append(groups, line)

          _other ->
            append(groups, line)
        end
      end)
      |> Enum.reverse()

    pad = String.duplicate(" ", column)

    {lines, settings, _placed?} =
      Enum.reduce(groups, {[], [], false}, fn
        {"type", _}, {lines, settings, placed?} ->
          {lines ++ [pad <> "type: around", pad <> "plugin: #{@around[type]}"], settings, placed?}

        {key, [own | more]}, {lines, settings, placed?} ->
          cond do
            own_key?(key) ->
              {lines ++ [pad <> own | more], settings, placed?}

            key == "disabled" ->
              enabled =
                if String.trim(own) == "disabled: true", do: [pad <> "enabled: false"], else: []

              {lines ++ enabled, settings, placed?}

            true ->
              shifted = ["  " <> pad <> own | Enum.map(more, &indent_more/1)]
              lines = if placed?, do: lines, else: lines ++ [:configuration]
              {lines, settings ++ shifted, true}
          end
      end)

    lines =
      Enum.flat_map(lines, fn
        :configuration -> [pad <> "configuration:" | settings]
        line -> [line]
      end)

    if dash? do
      [head | tail] = lines
      [String.slice(first, 0, column - 2) <> "- " <> String.slice(head, column..-1//1) | tail]
    else
      lines
    end
  end

  defp append([{key, lines} | groups], line), do: [{key, lines ++ [line]} | groups]
  defp append([], _line), do: []

  defp indent_more(line), do: if(String.trim(line) == "", do: line, else: "  " <> line)

  defp key_column(line) do
    case Regex.run(~r/^(\s*)(- )?[A-Za-z_]+:/, line) do
      [_, indent, dash] -> String.length(indent) + String.length(dash)
      [_, indent] -> String.length(indent)
    end
  end

  defp indentation(line), do: String.length(line) - String.length(String.trim_leading(line, " "))
end
