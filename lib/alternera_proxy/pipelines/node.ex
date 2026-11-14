defmodule AlterneraProxy.Pipelines.Node do
  @moduledoc """
  The nodes of a pipeline's step tree.

  The flow and On error (`Pipelines.Flow`) are each a list of nodes.
  A node is a step or a container.

  A step is one action. A plugin step names its plugin in `"plugin"` and
  carries that plugin's settings in `"settings"` (`Pipelines.Step`); the
  constructs Call and Close are stored the same way. The
  language's own steps name their kind in `"type"` instead:

    * `for_each` — `"settings"` (`Constructs.ForEach`), and `"steps"` when
      it runs steps of its own (an inline pipeline, under the path segment
      `each`) instead of calling a pipeline;
    * `async` — `"settings"` (`Constructs.Async`): a pipeline started
      in an exchange of its own that the exchange does not wait for, or
      `"steps"` of its own (under the path segment `async`);
    * `continue` and `upstream` — the pivots, with no settings.

  A For each or an Async that holds its steps is an inline scope
  (`inline_scope?/1`): its steps are a pipeline of their own, inside the
  pipeline. `without_inline/1` and `inline_scopes/1` are how a check keeps
  that pipeline apart.

  `step_kind/1` is a step's kind whichever way it is stored: the id
  `Pipelines.StepKinds` looks up. `settings/1` is its settings.

  A container holds lists of nodes:

    * `choice` — `"branches"`, each `%{"when" => [condition], "steps" =>
      [node]}`, and an optional `"otherwise"` list;
    * `try` — a body, `"steps"`, and `"catches"`, each `%{"errors" =>
      [type], "when" => [condition], "steps" => [node], "then" =>
      "continue" | "propagate"}`;
    * `around` — `"steps"`, held by the plugin it names in `"plugin"`,
      with that plugin's `"settings"`:
      * `response_cache` — run on a miss and replayed on a hit (`"key"`,
        `"ttl"`, `"store"`, `"skip_lookup_when"`, `"store_when"`,
        `"wait_ms"`, `"limits"`; spec 062, `Pipelines.Runner`);
      * `throttle` — whose outbound calls take turns: a `"name"` shared
        across the tenant's pipelines, `"calls"` per `"per_ms"`,
        `"max_concurrent"` and `"max_wait_ms"` (`Pipelines.Guards`);
      * `circuit_breaker` — whose outbound calls are refused while the
        partner keeps failing: a `"name"`, `"failures"`, `"open_ms"`,
        `"trial_calls"` and `"on"` (`Pipelines.Guards`).

  `type/1` names an around container by what it holds: `:cache`,
  `:throttle` or `:circuit_breaker` (`:around` for a plugin that holds
  nothing a container can, which a write refuses).

  Every node has an `"id"`, unique across the pipeline (the flow and On
  error, all depths), and may be disabled (`"enabled" => false`); a disabled
  container skips everything in it.

  The functions here read both forms a node comes in: stored (string keys,
  `"type" => "choice"`) and prepared by `Pipelines.Runner.prepare/2` (atom
  keys, `type: :choice`). Both are plain data.

  ## Paths

  A node's path names where it sits: the list (`flow` or `on_error`), then its position in
  each list down to it, with the list named where a container has more
  than one: `branch:<i>` and `otherwise` in a choice, `try` (the body) and
  `catch:<i>` in a try, `cache` in a Response cache, `throttle` and
  `circuit_breaker` in theirs, `each` in an inline For each, `async` in an inline
  Async. `"flow/2/branch:0/1"` is the second node of
  the first branch of the choice at position 2 of the flow.
  """

  @type t :: map()
  @type path :: String.t()

  # The plugins an around container can name, with the container kind
  # each makes.
  @around_kinds %{
    "response_cache" => :cache,
    "throttle" => :throttle,
    "circuit_breaker" => :circuit_breaker
  }

  # The steps stored under `"type"`: the language's own.
  @typed_steps ~w(for_each async continue upstream)

  @doc """
  `:step`, `:choice`, `:try`, `:cache`, `:throttle`, `:circuit_breaker`, or
  `:around` for an around container whose plugin holds nothing.
  """
  @spec type(t()) :: :step | :choice | :try | :cache | :throttle | :circuit_breaker | :around
  def type(node) when is_map(node) do
    case Map.get(node, "type", Map.get(node, :type)) do
      type when type in ["choice", :choice] -> :choice
      type when type in ["try", :try] -> :try
      type when type in ["around", :around] -> around_kind(get(node, :plugin))
      # The prepared form names the kind itself.
      type when type in [:cache, :throttle, :circuit_breaker] -> type
      _other -> :step
    end
  end

  defp around_kind(plugin), do: Map.get(@around_kinds, to_string(plugin), :around)

  @doc "The plugins an around container can name."
  @spec around_plugins() :: [String.t()]
  def around_plugins, do: Map.keys(@around_kinds)

  @doc "The plugin an around container of `kind` names: `around_plugin(:cache)` is `\"response_cache\"`."
  @spec around_plugin(:cache | :throttle | :circuit_breaker) :: String.t()
  def around_plugin(kind) do
    Enum.find_value(@around_kinds, fn {plugin, of} -> if of == kind, do: plugin end)
  end

  # The steps that run the pipeline their settings name in `"pipeline_id"`.
  @pipeline_steps ~w(call for_each async)

  @doc ~s(The kinds of step stored under `"type"` rather than `"plugin"`.)
  @spec typed_steps() :: [String.t()]
  def typed_steps, do: @typed_steps

  @doc """
  The kinds of step that run the pipeline their settings name
  (`"pipeline_id"`): Call, For each and Async. The call graph, the delete
  check, export, import and renames read that setting on them.
  """
  @spec pipeline_steps() :: [String.t()]
  def pipeline_steps, do: @pipeline_steps

  @doc "Whether `node` is a step of a kind that runs the pipeline it names (`pipeline_steps/0`)."
  @spec pipeline_step?(t()) :: boolean()
  def pipeline_step?(node), do: step_kind(node) in @pipeline_steps

  @doc """
  A step's kind, the id `Pipelines.StepKinds` looks up: its `"plugin"`, or
  its `"type"` for a step of the language's own (`for_each`, `async`,
  `continue`, `upstream`). Nil for a container or anything else.
  """
  @spec step_kind(t()) :: String.t() | nil
  def step_kind(node) when is_map(node) do
    case type(node) do
      :step ->
        case {get(node, :plugin), get(node, :type)} do
          {plugin, _type} when is_binary(plugin) and plugin != "" -> plugin
          {_plugin, type} when type in @typed_steps -> type
          _other -> nil
        end

      _container ->
        nil
    end
  end

  def step_kind(_node), do: nil

  @doc "A step's settings, or an around container's: `%{}` when it has none."
  @spec settings(t()) :: map()
  def settings(node) when is_map(node) do
    case get(node, :settings) do
      %{} = settings -> settings
      _none -> %{}
    end
  end

  def settings(_node), do: %{}

  @doc """
  An around container with its settings beside its own keys (`"key"`,
  `"ttl"`, `"name"` …), as the code that reads a container's settings
  one by one takes them; any other node as it is. Where a setting shares a
  name with one of the node's own keys (`"id"`, `"steps"`, `"enabled"`),
  the node's own value wins; the save check refuses such a setting
  (`FlowCheck`), so only an unchecked node can hold one.
  """
  @spec with_settings_inline(t()) :: t()
  def with_settings_inline(node) when is_map(node) do
    if container?(node) and is_map(get(node, :settings)),
      do: node |> Map.drop(["settings", :settings]) |> then(&Map.merge(settings(node), &1)),
      else: node
  end

  def with_settings_inline(node), do: node

  @doc """
  A new step of `kind` in its stored form: `%{"plugin" => kind, "settings"
  => settings}`, or `%{"type" => kind, …}` for a kind stored under its
  type, a pivot without settings. `attrs` (`"id"`, …) are merged in.
  """
  @spec new_step(String.t(), map(), map()) :: t()
  def new_step(kind, settings \\ %{}, attrs \\ %{})

  def new_step(kind, _settings, attrs) when kind in ["continue", "upstream"],
    do: Map.merge(%{"type" => kind}, attrs)

  def new_step(kind, settings, attrs) when kind in ["for_each", "async"],
    do: Map.merge(%{"type" => kind, "settings" => settings}, attrs)

  def new_step(kind, settings, attrs),
    do: Map.merge(%{"plugin" => kind, "settings" => settings}, attrs)

  @doc "The guard containers: kinds that hold one list of steps and gate their calls."
  @spec guard_types() :: [:throttle | :circuit_breaker]
  def guard_types, do: [:throttle, :circuit_breaker]

  @doc "Whether the node is a Throttle or a Circuit breaker."
  @spec guard?(t()) :: boolean()
  def guard?(node), do: type(node) in guard_types()

  @doc "Whether the node is a container (`choice`, `try` or `around`)."
  @spec container?(t()) :: boolean()
  def container?(node), do: type(node) != :step

  @doc "The node's id, or nil."
  @spec id(t()) :: String.t() | nil
  def id(node) when is_map(node) do
    case Map.get(node, "id", Map.get(node, :id)) do
      id when is_binary(id) -> id
      _other -> nil
    end
  end

  @doc "Whether the node is disabled (`enabled` is `false`, or a prepared `disabled: true`)."
  @spec disabled?(t()) :: boolean()
  def disabled?(node) when is_map(node) do
    Map.get(node, "enabled", Map.get(node, :enabled)) == false or
      Map.get(node, :disabled) == true
  end

  @doc """
  The lists a container holds, each with the path segment that names it,
  in walk order: a choice's branches then `otherwise`, a try's body then
  its catches, a cache's steps. A step holds none, but for an inline scope's
  steps.
  """
  @spec children(t()) :: [{String.t(), [t()]}]
  def children(node) do
    case type(node) do
      :step ->
        if inline_scope?(node), do: [{inline_segment(node), steps(node)}], else: []

      :choice ->
        branches =
          node
          |> get(:branches)
          |> List.wrap()
          |> Enum.with_index(fn branch, index -> {"branch:#{index}", steps(branch)} end)

        branches ++ [{"otherwise", List.wrap(get(node, :otherwise))}]

      :try ->
        catches =
          node
          |> get(:catches)
          |> List.wrap()
          |> Enum.with_index(fn handler, index -> {"catch:#{index}", steps(handler)} end)

        [{"try", steps(node)} | catches]

      :cache ->
        [{"cache", steps(node)}]

      guard when guard in [:throttle, :circuit_breaker] ->
        [{Atom.to_string(guard), steps(node)}]

      :around ->
        [{"around", steps(node)}]
    end
  end

  # The steps that may hold steps of their own, with the path segment
  # those steps sit under.
  @inline_segments %{"for_each" => "each", "async" => "async"}

  @doc "Whether the node is a For each or an Async that holds its own steps."
  @spec inline_scope?(t()) :: boolean()
  def inline_scope?(node) when is_map(node),
    do: Map.has_key?(@inline_segments, step_kind(node)) and is_list(get(node, :steps))

  def inline_scope?(_node), do: false

  @doc """
  The path segment an inline scope's steps sit under: `each` in a For
  each, `async` in an Async.
  """
  @spec inline_segment(t()) :: String.t()
  def inline_segment(node), do: Map.fetch!(@inline_segments, step_kind(node))

  @doc """
  The kinds of step that may hold steps of their own: For each and Async.
  The editor, the save check, export and the runner ask this, not a list
  of their own.
  """
  @spec inline_scope_kinds() :: [String.t()]
  def inline_scope_kinds, do: ~w(for_each async)

  @doc "Whether `kind` is a kind of step that may hold steps of its own."
  @spec inline_scope_kind?(term()) :: boolean()
  def inline_scope_kind?(kind), do: Map.has_key?(@inline_segments, kind)

  @doc """
  The side the steps of an inline scope of `kind` run on, for a scope
  standing on `side`: an Async's on its run's own request wherever it
  stands; a For each's as a called pipeline's on the loop's side, the
  request for `answer` and the response for `on_error`. `side` is an atom
  or a string, and the answer the same.
  """
  @spec inline_side(String.t() | nil, atom() | String.t()) :: atom() | String.t()
  def inline_side("async", side), do: as_given(:request, side)

  def inline_side(_loop, side) when side in [:response, :on_error, "response", "on_error"],
    do: as_given(:response, side)

  def inline_side(_loop, side), do: as_given(:request, side)

  defp as_given(side, given) when is_binary(given), do: Atom.to_string(side)
  defp as_given(side, _given), do: side

  @doc """
  `nodes` without what their inline scopes hold: the pipeline itself, as
  against the inline pipelines in it.
  """
  @spec without_inline([t()]) :: [t()]
  def without_inline(nodes) when is_list(nodes) do
    map_tree(nodes, "", fn
      node, _path when is_map(node) ->
        if inline_scope?(node), do: Map.drop(node, ["steps", :steps]), else: node

      node, _path ->
        node
    end)
  end

  def without_inline(other), do: other

  @doc """
  The inline scopes of `nodes` (`inline_scope?/1`), at any depth, one in
  another's included.
  """
  @spec inline_scopes([t()]) :: [t()]
  def inline_scopes(nodes), do: nodes |> steps_in() |> Enum.filter(&inline_scope?/1)

  @doc ~s{A path from its list and segments: `path("flow", [2, "branch:0", 1])`.}
  @spec path(String.t() | atom(), [String.t() | non_neg_integer()]) :: path()
  def path(section, segments), do: Enum.map_join([section | segments], "/", &to_string/1)

  @doc "The path of the node at `index` of the list at `parent` (a section name or a path)."
  @spec child_path(path() | atom(), String.t() | nil, non_neg_integer()) :: path()
  def child_path(parent, nil, index), do: "#{parent}/#{index}"
  def child_path(parent, segment, index), do: "#{parent}/#{segment}/#{index}"

  @doc """
  Every node of `nodes` and below, depth first, each with its path under
  `section` (a section name, or the path of the list they sit in), as
  `{node, path}`. With `skip_disabled: true`, a disabled container's
  contents are left out (the container itself is listed).
  """
  @spec flatten([t()], path() | atom(), keyword()) :: [{t(), path()}]
  def flatten(nodes, section, opts \\ []) do
    nodes
    |> walk(section, fn node, path -> {node, path} end, opts)
  end

  @doc """
  Calls `fun.(node, path)` on every node of `nodes` and below, depth first
  (a container before what it holds), and returns the results in that
  order. Options as `flatten/3`.
  """
  @spec walk([t()], path() | atom(), (t(), path() -> term()), keyword()) :: [term()]
  def walk(nodes, section, fun, opts \\ []) do
    skip_disabled? = Keyword.get(opts, :skip_disabled, false)

    nodes
    |> do_walk(to_string(section), nil, fun, skip_disabled?, [])
    |> :lists.reverse()
  end

  defp do_walk(nodes, parent, segment, fun, skip_disabled?, acc) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {node, index}, acc ->
      path = child_path(parent, segment, index)
      acc = [fun.(node, path) | acc]

      if is_map(node) and not (skip_disabled? and disabled?(node)) do
        node
        |> children()
        |> Enum.reduce(acc, fn {child_segment, list}, acc ->
          do_walk(list, path, child_segment, fun, skip_disabled?, acc)
        end)
      else
        acc
      end
    end)
  end

  defp do_walk(_other, _parent, _segment, _fun, _skip_disabled?, acc), do: acc

  @doc "The ids of every node of `nodes` and below (nodes without one left out)."
  @spec ids([t()]) :: [String.t()]
  def ids(nodes) do
    nodes
    |> walk("", fn node, _path -> if is_map(node), do: id(node) end)
    |> Enum.reject(&is_nil/1)
  end

  @doc "Every plugin step of `nodes` and below, depth first (containers left out)."
  @spec steps_in([t()], keyword()) :: [t()]
  def steps_in(nodes, opts \\ []) do
    nodes
    |> flatten("", opts)
    |> Enum.flat_map(fn {node, _path} ->
      if is_map(node) and type(node) == :step, do: [node], else: []
    end)
  end

  @doc """
  Rebuilds a tree: `fun` gets each node with its path, after its children
  were rebuilt, and returns the node to keep.
  """
  @spec map_tree([t()], path() | atom(), (t(), path() -> t())) :: [t()]
  def map_tree(nodes, section, fun), do: map_list(nodes, to_string(section), nil, fun)

  defp map_list(nodes, parent, segment, fun) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.map(fn {node, index} ->
      path = child_path(parent, segment, index)
      fun.(map_children(node, path, fun), path)
    end)
  end

  defp map_list(other, _parent, _segment, _fun), do: other

  defp map_children(node, path, fun) when is_map(node) do
    case type(node) do
      :step ->
        if inline_scope?(node),
          do: update(node, :steps, &map_list(&1, path, inline_segment(node), fun)),
          else: node

      :choice ->
        node
        |> update(:branches, fn branches ->
          branches
          |> Enum.with_index()
          |> Enum.map(fn {branch, index} ->
            update(branch, :steps, &map_list(&1, path, "branch:#{index}", fun))
          end)
        end)
        |> update(:otherwise, &map_list(&1, path, "otherwise", fun))

      :try ->
        node
        |> update(:steps, &map_list(&1, path, "try", fun))
        |> update(:catches, fn catches ->
          catches
          |> Enum.with_index()
          |> Enum.map(fn {handler, index} ->
            update(handler, :steps, &map_list(&1, path, "catch:#{index}", fun))
          end)
        end)

      :cache ->
        update(node, :steps, &map_list(&1, path, "cache", fun))

      guard when guard in [:throttle, :circuit_breaker] ->
        update(node, :steps, &map_list(&1, path, Atom.to_string(guard), fun))

      :around ->
        update(node, :steps, &map_list(&1, path, "around", fun))
    end
  end

  defp map_children(node, _path, _fun), do: node

  @doc """
  Rebuilds a tree depth first, threading an accumulator: `fun.(node, acc)`
  gets each node before what it holds and returns `{node, acc}`; the
  returned node's lists are then rebuilt the same way. The order is the
  walk order of `flatten/3`.
  """
  @spec map_reduce_tree([t()], acc, (t(), acc -> {t(), acc})) :: {[t()], acc} when acc: term()
  def map_reduce_tree(nodes, acc, fun) when is_list(nodes) do
    Enum.map_reduce(nodes, acc, fn node, acc ->
      {node, acc} = fun.(node, acc)
      map_reduce_children(node, acc, fun)
    end)
  end

  def map_reduce_tree(other, acc, _fun), do: {other, acc}

  defp map_reduce_children(node, acc, fun) when is_map(node) do
    case type(node) do
      :step ->
        if inline_scope?(node),
          do: reduce_key(node, :steps, acc, &map_reduce_tree(&1, &2, fun)),
          else: {node, acc}

      :choice ->
        {node, acc} =
          reduce_key(node, :branches, acc, fn branches, acc ->
            Enum.map_reduce(branches, acc, fn branch, acc ->
              reduce_key(branch, :steps, acc, &map_reduce_tree(&1, &2, fun))
            end)
          end)

        reduce_key(node, :otherwise, acc, &map_reduce_tree(&1, &2, fun))

      :try ->
        {node, acc} = reduce_key(node, :steps, acc, &map_reduce_tree(&1, &2, fun))

        reduce_key(node, :catches, acc, fn catches, acc ->
          Enum.map_reduce(catches, acc, fn handler, acc ->
            reduce_key(handler, :steps, acc, &map_reduce_tree(&1, &2, fun))
          end)
        end)

      type when type in [:cache, :throttle, :circuit_breaker, :around] ->
        reduce_key(node, :steps, acc, &map_reduce_tree(&1, &2, fun))
    end
  end

  defp map_reduce_children(node, acc, _fun), do: {node, acc}

  defp reduce_key(map, key, acc, fun) when is_map(map) do
    string_key = Atom.to_string(key)

    cond do
      is_list(Map.get(map, string_key)) ->
        {list, acc} = fun.(Map.fetch!(map, string_key), acc)
        {Map.put(map, string_key, list), acc}

      is_list(Map.get(map, key)) ->
        {list, acc} = fun.(Map.fetch!(map, key), acc)
        {Map.put(map, key, list), acc}

      true ->
        {map, acc}
    end
  end

  defp reduce_key(other, _key, acc, _fun), do: {other, acc}

  # A key of a stored (string) or prepared (atom) node.
  defp get(map, key) when is_map(map), do: Map.get(map, Atom.to_string(key), Map.get(map, key))
  defp get(_other, _key), do: nil

  defp steps(map), do: List.wrap(get(map, :steps))

  defp update(map, key, fun) when is_map(map) do
    string_key = Atom.to_string(key)

    cond do
      Map.has_key?(map, string_key) -> Map.update!(map, string_key, &apply_list(&1, fun))
      Map.has_key?(map, key) -> Map.update!(map, key, &apply_list(&1, fun))
      true -> map
    end
  end

  defp update(other, _key, _fun), do: other

  defp apply_list(list, fun) when is_list(list), do: fun.(list)
  defp apply_list(other, _fun), do: other
end
