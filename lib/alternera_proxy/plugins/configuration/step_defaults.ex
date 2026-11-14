defmodule AlterneraProxy.Plugins.Configuration.StepDefaults do
  @moduledoc """
  Per-plugin step defaults, `on_error` and `timeout_ms`, which a pipeline's
  Configuration steps keep under `plugins.<id>.step_defaults`
  (`Plugins.Configuration.PluginSettings`) and the editor writes into a
  step of that plugin when one is added to the pipeline.

  They are edit-time only. Nothing reads them when the pipeline compiles
  or runs, so a change to them changes no step that exists; the
  Configuration editor offers a review that applies a changed default to
  the steps still holding the previous one (`holders/3`).

  `of_flow/1` reads them from the pipeline's Configuration steps that run
  whenever the pipeline does: the nodes of Before, Implementation and
  After, and the body of a Try or an Around among them, enabled ones only.
  A step inside a Choice, a catch, a Cache, a guard, a For each or the On
  error section runs only sometimes, so it gives none. Of those steps the
  last in the flow wins, key by key. Enclosing pipelines are not read:
  which pipelines enclose this one depends on the request.

  "Added" is every way a step is created: the palette, Add branch, the
  Parallel and Text layouts, the MCP editing tools and recipes. Import, a
  release, Edit a copy and a paste carry an author's choice already and
  take none.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Plugins.Configuration.PluginSettings

  @keys ~w(on_error timeout_ms)
  # The lists that run whenever their container does.
  @always_segments ["try", "around"]

  @doc "The node keys a default sets."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc """
  The step defaults of a pipeline (its sections map, string or atom keys),
  by plugin id: the unconditional Configuration steps', the last one in
  the flow winning key by key.
  """
  @spec of_flow(map() | nil) :: PluginSettings.defaults()
  def of_flow(pipeline) when is_map(pipeline) do
    [:before, :implementation, :after]
    |> Enum.flat_map(&unconditional(Flow.get(pipeline, &1)))
    |> Enum.filter(&(Node.step_kind(&1) == "configuration"))
    |> Enum.reduce(%{}, fn step, acc ->
      step
      |> Node.settings()
      |> plugins_of()
      |> PluginSettings.step_defaults()
      |> Enum.reduce(acc, fn {id, defaults}, acc ->
        Map.update(acc, id, defaults, &Map.merge(&1, defaults))
      end)
    end)
  end

  def of_flow(_pipeline), do: %{}

  defp unconditional(nodes) when is_list(nodes) do
    Enum.flat_map(nodes, fn
      node when is_map(node) ->
        if Node.disabled?(node) do
          []
        else
          inner =
            for {segment, list} <- Node.children(node),
                segment in @always_segments,
                child <- unconditional(list),
                do: child

          [node | inner]
        end

      _other ->
        []
    end)
  end

  defp unconditional(_other), do: []

  defp plugins_of(settings),
    do: Map.get(settings, "plugins", Map.get(settings, :plugins))

  @doc """
  `node` (a stored step, string keys) as a new step: its plugin's defaults
  written in, else its plugin's own On error. A step added from the palette
  holds the plugin's own On error (`Step.initial_policy/1`, where `"fail"`
  is stored as no key), one typed in the Text layout or written through
  MCP holds none, and neither has a timeout until its author picks one. So
  a step that stores no `on_error` takes the default, else the plugin's
  own (Set continues); one that still holds the plugin's own takes the
  default; and a missing `timeout_ms` is filled. An `on_error` the author
  wrote that differs from the plugin's own stays. A container and a pivot
  come back as they are.
  """
  @spec stamp(map(), PluginSettings.defaults()) :: map()
  def stamp(node, defaults) when is_map(node) and is_map(defaults) do
    with :step <- Node.type(node),
         id when is_binary(id) <- Node.step_kind(node) do
      own = Map.get(defaults, id) || %{}

      node
      |> stamp_policy(id, Map.get(own, "on_error"))
      |> stamp_timeout(Map.get(own, "timeout_ms"))
    else
      _none -> node
    end
  end

  def stamp(node, _defaults), do: node

  # No default: a step that stores no On error starts with its plugin's own.
  defp stamp_policy(node, id, nil) do
    if node_value(node, "on_error") == nil,
      do: put_policy(node, Step.initial_policy(id)),
      else: node
  end

  defp stamp_policy(node, id, policy) do
    if node_value(node, "on_error") != nil and Step.policy(node) != Step.initial_policy(id),
      do: node,
      else: put_policy(node, policy)
  end

  defp put_policy(node, "fail"), do: Map.drop(node, ["on_error", :on_error])
  defp put_policy(node, policy), do: node |> Map.delete(:on_error) |> Map.put("on_error", policy)

  defp stamp_timeout(node, nil), do: node

  defp stamp_timeout(node, ms) do
    if node_value(node, "timeout_ms") in [nil, ""],
      do: node |> Map.delete(:timeout_ms) |> Map.put("timeout_ms", ms),
      else: node
  end

  @doc """
  Every step of `nodes` and below with its plugin's defaults written in
  (`stamp/2`), for a block of new nodes: a recipe's, an added branch's.
  """
  @spec stamp_all([map()], PluginSettings.defaults()) :: [map()]
  def stamp_all(nodes, defaults) when is_list(nodes),
    do: Node.map_tree(nodes, "", fn node, _path -> stamp(node, defaults) end)

  @doc """
  `changes` (a pipeline's sections, or the attributes of a write that
  gives some of them; atom or string keys) with every step new against
  `stored` stamped (`stamp/2`: the step defaults, else the plugin's own On
  error) (an id `stored` does not hold; nil
  for a new pipeline). The defaults are read from the pipeline the write
  leaves: `changes`' sections, `stored`'s for the rest. For a write that
  bypasses the editing session (the MCP `create_pipeline`,
  `update_pipeline` and `save_pipeline_text` tools); a step whose id the
  pipeline had is left as it is, so a step that exists never changes.
  """
  @spec stamp_new(map(), map() | nil) :: map()
  def stamp_new(changes, stored) when is_map(changes) do
    stored = stored || %{}
    given = Enum.filter(Flow.keys(), &section_key(changes, &1))

    view =
      Map.new(Flow.keys(), fn key ->
        source = if key in given, do: changes, else: stored
        {Atom.to_string(key), Flow.get(source, key)}
      end)

    defaults = of_flow(view)

    if given == [] do
      changes
    else
      known = stored |> sections() |> Enum.flat_map(&Node.ids/1) |> MapSet.new()
      stamp_where(changes, given, defaults, &(not MapSet.member?(known, &1)))
    end
  end

  @doc """
  `pipeline` (a document, or a pipeline's sections) with the step defaults
  of its own Configuration steps written into its steps whose ids are in
  `ids`. For the Text layout (`PipelinesLive.Editor.TextMode`): a step the
  session stamped while the text still showed it without the defaults
  keeps them when the next text arrives.
  """
  @spec stamp_ids(map(), MapSet.t(String.t())) :: map()
  def stamp_ids(pipeline, ids) when is_map(pipeline) do
    given = Enum.filter(Flow.keys(), &section_key(pipeline, &1))
    defaults = of_flow(pipeline)

    if MapSet.size(ids) == 0,
      do: pipeline,
      else: stamp_where(pipeline, given, defaults, &MapSet.member?(ids, &1))
  end

  defp stamp_where(changes, given, defaults, stamp?) do
    Enum.reduce(given, changes, fn key, acc ->
      field = section_key(acc, key)

      nodes =
        Node.map_tree(Map.fetch!(acc, field), "", fn node, _path ->
          if is_map(node) and stamp?.(Node.id(node) || ""),
            do: stamp(node, defaults),
            else: node
        end)

      Map.put(acc, field, nodes)
    end)
  end

  # The key a section is under in `map`, when it holds a list there.
  defp section_key(map, key) do
    cond do
      is_list(Map.get(map, key)) -> key
      is_list(Map.get(map, Atom.to_string(key))) -> Atom.to_string(key)
      true -> nil
    end
  end

  defp sections(pipeline) when is_map(pipeline),
    do: Enum.map(Flow.keys(), &Flow.get(pipeline, &1))

  defp sections(_none), do: []

  @doc """
  The steps of `plugin` in `pipeline` a change of its defaults from
  `previous` to `current` (each `%{"on_error" => …, "timeout_ms" => …}`,
  keys optional) would change: those whose value of a changed key is not
  the new default. Each is `%{id, path, node, keys, ticked}`, `keys` the
  changed keys it differs in, `ticked` when it holds the previous default
  or no value in each of them; any other value is the author's choice. A
  step without an id is left out (the review applies by id).

  On error is compared as it acts: a step that stores none fails, and a
  default that sets none means the plugin's own (`Step.initial_policy/1`).
  """
  @spec holders(map(), String.t(), {map(), map()}) :: [map()]
  def holders(pipeline, plugin, {previous, current}) do
    changed = for key <- @keys, Map.get(previous, key) != Map.get(current, key), do: key

    if changed == [] do
      []
    else
      for name <- Flow.names(),
          {node, path} <- Node.flatten(Flow.get(pipeline, String.to_existing_atom(name)), name),
          is_map(node),
          Node.type(node) == :step,
          Node.step_kind(node) == plugin,
          id = Node.id(node),
          is_binary(id),
          differs = Enum.filter(changed, &(acting(node, &1) != meant(plugin, current, &1))),
          differs != [] do
        %{
          id: id,
          path: path,
          node: node,
          keys: differs,
          ticked:
            Enum.all?(differs, fn key ->
              acting(node, key) == meant(plugin, previous, key) or
                node_value(node, key) in [nil, ""]
            end)
        }
      end
    end
  end

  @doc "A node's `on_error` or `timeout_ms` as stored, nil when it holds none."
  @spec node_value(map(), String.t()) :: term()
  def node_value(node, key) when key in @keys,
    do: Map.get(node, key, Map.get(node, String.to_existing_atom(key)))

  defp acting(node, "on_error"), do: Step.policy(node)
  defp acting(node, key), do: node_value(node, key)

  defp meant(plugin, defaults, "on_error"),
    do: Map.get(defaults, "on_error") || Step.initial_policy(plugin)

  defp meant(_plugin, defaults, key), do: Map.get(defaults, key)

  @doc """
  `pipeline` with the steps whose ids are in `ids` given `current`'s
  values for the keys the default changed (a key the new default drops is
  removed from the step, which then takes the plugin's own).
  """
  @spec apply_to(map(), MapSet.t(String.t()), [String.t()], map()) :: map()
  def apply_to(pipeline, ids, keys, current) do
    Enum.reduce(Flow.names(), pipeline, fn name, acc ->
      case Map.fetch(acc, name) do
        {:ok, nodes} when is_list(nodes) ->
          Map.put(
            acc,
            name,
            Node.map_tree(nodes, "", fn node, _path ->
              if is_map(node) and MapSet.member?(ids, Node.id(node) || ""),
                do: put_keys(node, keys, current),
                else: node
            end)
          )

        _other ->
          acc
      end
    end)
  end

  defp put_keys(node, keys, current) do
    Enum.reduce(keys, node, fn key, node ->
      case Map.get(current, key) do
        nil -> Map.drop(node, [key, String.to_existing_atom(key)])
        value -> node |> Map.delete(String.to_existing_atom(key)) |> Map.put(key, value)
      end
    end)
  end
end
