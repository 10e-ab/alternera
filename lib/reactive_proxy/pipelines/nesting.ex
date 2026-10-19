defmodule ReactiveProxy.Pipelines.Nesting do
  @moduledoc """
  How a tenant's matched pipelines nest, as the save sees it (spec 059
  part 2, FR-022, Q5, Q9): which pipelines can run inside a wrapper's
  Continue, which wrap a pipeline, and which `provided` values each reads
  and writes.

  `classify/2` compares a wrapper's match with a candidate's, pair by
  pair, deciding what is cheap to decide:

    * host patterns (`HostPattern`): any, the same host, a host below a
      `*.suffix`;
    * methods: a candidate's set inside, outside or across the wrapper's;
    * paths: a literal candidate path (`equals`, or a `template` without
      parameters) tested against the wrapper's path conditions
      (`Matcher`), or the same path conditions on both.

  A decided pair that does not hold is `:never`; every pair decided and
  holding is `:matches` (every request the candidate takes passes the
  wrapper); anything else is `:may_match`: two regexes, a template with
  parameters, a header or query condition of the wrapper, a candidate
  that takes any method or host, and a candidate with no path condition
  inside a wrapper that has one (a catch-all, Q9). The run time is the
  authority (`Pipelines.Runner`); the save warns only about `:matches`.

  `endpoint?/1` says whether a pipeline makes the response (its own
  Implementation, or an Upstream), not a Continue. `provides/1` and
  `provided_writes/2` are the `provided` names a pipeline's To rows (and
  a step's `target`) write; `provided_reads/2` the ones its nodes read (a
  `provided` location, `${provided.<name>}`, a `provided` condition, Lua
  `provided.<name>`).
  """

  alias ReactiveProxy.HostPattern
  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.Matcher
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Plugins.Script.Reads

  @type class :: :matches | :may_match | :never

  @template ~r/\$\{provided\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.[^}]*)?\}/

  @doc "How `candidate` relates to `wrapper`'s match (see the module doc)."
  @spec classify(map(), map()) :: class()
  def classify(wrapper, candidate) do
    w = conditions(wrapper)
    c = conditions(candidate)

    [
      host_pair(Map.get(wrapper, :host_pattern), Map.get(candidate, :host_pattern)),
      method_pair(methods(w), methods(c)),
      path_pair(of_type(w, "path"), of_type(c, "path")),
      if(Enum.any?(w, &(type(&1) not in ["path", "method"])), do: :maybe, else: :yes)
    ]
    |> verdict()
  end

  defp verdict(pairs) do
    cond do
      :no in pairs -> :never
      Enum.all?(pairs, &(&1 == :yes)) -> :matches
      true -> :may_match
    end
  end

  # -- hosts ------------------------------------------------------------------

  defp host_pair(wrapper, candidate) do
    case {parse_host(wrapper), parse_host(candidate)} do
      {:any, _candidate} ->
        :yes

      {_wrapper, :any} ->
        :maybe

      {{:exact, host, port}, {:exact, host, other}} ->
        port_pair(port, other)

      {{:exact, _host, _port}, {:exact, _other, _other_port}} ->
        :no

      {{:suffix, suffix, port}, {:exact, host, other}} ->
        below_pair(host, suffix, port, other)

      {{:suffix, suffix, port}, {:suffix, inner, other}} ->
        suffix_pair(suffix, inner, port, other)

      {{:exact, host, _port}, {:suffix, suffix, _other}} ->
        if below?(host, suffix), do: :maybe, else: :no

      _undecided ->
        :maybe
    end
  end

  defp parse_host(nil), do: :any

  defp parse_host(pattern) do
    case HostPattern.parse(pattern) do
      {:ok, :any} -> :any
      {:ok, {tier, host, port}} when tier in [:exact, :suffix] -> {tier, host, port}
      _other -> :undecided
    end
  end

  defp port_pair(nil, _candidate), do: :yes
  defp port_pair(port, port), do: :yes
  defp port_pair(_port, nil), do: :maybe
  defp port_pair(_port, _other), do: :no

  defp below_pair(host, suffix, port, other),
    do: if(below?(host, suffix), do: port_pair(port, other), else: :no)

  defp suffix_pair(suffix, inner, port, other) do
    cond do
      inner == suffix or below?(inner, suffix) -> port_pair(port, other)
      below?(suffix, inner) -> :maybe
      true -> :no
    end
  end

  defp below?(host, suffix), do: String.ends_with?(host, "." <> suffix)

  # -- methods ----------------------------------------------------------------

  # nil: any method.
  defp methods(conditions) do
    case of_type(conditions, "method") do
      [] ->
        nil

      found ->
        found
        |> Enum.map(fn condition ->
          condition |> Map.get("value") |> List.wrap() |> Enum.map(&String.upcase(to_string(&1)))
        end)
        |> Enum.reduce(&intersect/2)
        |> MapSet.new()
    end
  end

  defp intersect(a, b), do: Enum.filter(a, &(&1 in b))

  defp method_pair(nil, _candidate), do: :yes
  defp method_pair(_wrapper, nil), do: :maybe

  defp method_pair(wrapper, candidate) do
    cond do
      MapSet.subset?(candidate, wrapper) -> :yes
      MapSet.disjoint?(candidate, wrapper) -> :no
      true -> :maybe
    end
  end

  # -- paths ------------------------------------------------------------------

  defp path_pair([], _candidate), do: :yes
  defp path_pair(_wrapper, []), do: :maybe

  defp path_pair(wrapper, candidate) do
    case Enum.find_value(candidate, &literal_path/1) do
      nil ->
        if Enum.sort(wrapper) == Enum.sort(candidate), do: :yes, else: :maybe

      path ->
        request = %{method: "GET", host: "nesting.invalid", path: path, headers: %{}}

        if Matcher.conditions_match?(%{conditions: wrapper}, Map.put(request, :url, path)),
          do: :yes,
          else: :no
    end
  end

  defp literal_path(condition) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value")

    case {Map.get(condition, "operator", "equals"), pattern} do
      {"equals", path} when is_binary(path) -> path
      {"template", path} when is_binary(path) -> unless String.contains?(path, "{"), do: path
      _other -> nil
    end
  end

  defp conditions(pipeline) do
    case Map.get(pipeline, :conditions) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _none -> []
    end
  end

  defp of_type(conditions, type), do: Enum.filter(conditions, &(type(&1) == type))
  defp type(condition), do: Map.get(condition, "type")

  # -- endpoints and wrappers ---------------------------------------------------

  @doc "Whether `pipeline` makes the response: own steps or an Upstream, not a Continue."
  @spec endpoint?(map()) :: boolean()
  def endpoint?(pipeline), do: Flow.pivot_kind(pipeline) != :continue

  @doc "Whether `pipeline` wraps the pipelines after it: its pivot is a Continue."
  @spec wrapper?(map()) :: boolean()
  def wrapper?(pipeline), do: Flow.pivot_kind(pipeline) == :continue

  @doc """
  The endpoints among `pipelines` that can run inside `wrapper`'s
  Continue (enabled, after it in cascade order, not `:never`), in cascade
  order, each `%{pipeline, class, endpoint?: true, provides}`.
  """
  @spec inner(map(), [map()]) :: [map()]
  def inner(wrapper, pipelines) do
    pipelines
    |> Enum.filter(&(enabled?(&1) and after?(&1, wrapper) and endpoint?(&1)))
    |> Enum.sort_by(&order/1)
    |> Enum.flat_map(fn candidate ->
      case classify(wrapper, candidate) do
        :never ->
          []

        class ->
          [%{pipeline: candidate, class: class, endpoint?: true, provides: provides(candidate)}]
      end
    end)
  end

  @doc """
  The pipelines among `pipelines` with a Continue that can wrap
  `pipeline` (enabled, before it in cascade order, not `:never`), in
  cascade order, each `%{pipeline, class, expects}`.
  """
  @spec wrappers(map(), [map()]) :: [map()]
  def wrappers(pipeline, pipelines) do
    pipelines
    |> Enum.filter(&(enabled?(&1) and after?(pipeline, &1) and wrapper?(&1)))
    |> Enum.sort_by(&order/1)
    |> Enum.flat_map(fn wrapper ->
      case classify(wrapper, pipeline) do
        :never -> []
        class -> [%{pipeline: wrapper, class: class, expects: Map.get(wrapper, :expects) || []}]
      end
    end)
  end

  defp enabled?(pipeline), do: Map.get(pipeline, :enabled) != false

  # Whether `candidate` comes after `wrapper` in the cascade: a higher
  # priority number, or the same and a later name; never itself. A stored
  # priority is never nil (default 100); the default only covers a map
  # built in code.
  defp after?(candidate, wrapper) do
    not same?(candidate, wrapper) and order(candidate) > order(wrapper)
  end

  defp same?(a, b) do
    id = Map.get(a, :id)
    (id != nil and to_string(id) == to_string(Map.get(b, :id))) or a == b
  end

  defp order(pipeline), do: {Map.get(pipeline, :priority) || 100, Map.get(pipeline, :name) || ""}

  # -- provided reads and writes -------------------------------------------------

  @doc "The `provided` names `pipeline`'s nodes write, sorted."
  @spec provides(map()) :: [String.t()]
  def provides(pipeline) do
    Flow.keys()
    |> Enum.flat_map(&provided_writes(Flow.get(pipeline, &1), &1))
    |> Enum.flat_map(fn {_node, names} -> names end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  The `provided` names each node of `nodes` writes itself (a To row's
  `to`, a step's `target`), as `{node, names}` for the nodes that write
  any, depth first; `node` is the node's id or its path under `section`.
  """
  @spec provided_writes([map()], atom() | String.t()) :: [{String.t(), [String.t()]}]
  def provided_writes(nodes, section) do
    nodes
    |> own_nodes(section)
    |> Enum.map(fn {id, own} -> {id, own |> writes() |> Enum.uniq() |> Enum.sort()} end)
    |> Enum.reject(fn {_id, names} -> names == [] end)
  end

  @doc """
  The `provided` names each node of `nodes` reads itself, as
  `provided_writes/2` lists them, with the node's path:
  `{node, path, names}`.
  """
  @spec provided_reads([map()], atom() | String.t()) ::
          [{String.t(), String.t(), [String.t()]}]
  def provided_reads(nodes, section) when is_list(nodes) do
    nodes
    |> Node.walk(section, fn node, path -> {Node.id(node) || path, path, own(node)} end)
    |> Enum.map(fn {id, path, own} ->
      {id, path, own |> reads() |> Enum.uniq() |> Enum.sort()}
    end)
    |> Enum.reject(fn {_id, _path, names} -> names == [] end)
  end

  def provided_reads(_other, _section), do: []

  defp own_nodes(nodes, section) when is_list(nodes),
    do: Node.walk(nodes, section, fn node, path -> {Node.id(node) || path, own(node)} end)

  defp own_nodes(_other, _section), do: []

  # What a node holds itself: a step whole, a container's conditions.
  defp own(node) when is_map(node) do
    case Node.type(node) do
      :step -> node
      :choice -> %{"branches" => without_steps(Map.get(node, "branches"))}
      :try -> %{"catches" => without_steps(Map.get(node, "catches"))}
    end
  end

  defp without_steps(list) when is_list(list),
    do: Enum.map(list, &if(is_map(&1), do: Map.drop(&1, ["steps", :steps]), else: &1))

  defp without_steps(_other), do: []

  defp writes(%{} = map) when not is_struct(map) do
    Enum.flat_map(map, fn
      {key, %{"in" => "provided", "name" => name}}
      when key in ["to", "target"] and is_binary(name) ->
        [String.trim(name)]

      {_key, value} ->
        writes(value)
    end)
  end

  defp writes(list) when is_list(list), do: Enum.flat_map(list, &writes/1)
  defp writes(_other), do: []

  defp reads(%{"plugin" => "script", "settings" => %{"source" => source} = settings} = step)
       when is_binary(source) do
    lua = for "provided." <> name <- Reads.analyse(source).fields, do: name
    lua ++ reads(Map.put(step, "settings", Map.delete(settings, "source")))
  end

  defp reads(%{"type" => "provided", "name" => name} = condition) when is_binary(name),
    do: [String.trim(name) | reads(Map.drop(condition, ["type", "name"]))]

  defp reads(%{} = map) when not is_struct(map) do
    Enum.flat_map(map, fn
      {key, %{"in" => "provided"}} when key in ["to", "target"] -> []
      {_key, %{"in" => "provided", "name" => name}} when is_binary(name) -> [String.trim(name)]
      {_key, value} -> reads(value)
    end)
  end

  defp reads(list) when is_list(list), do: Enum.flat_map(list, &reads/1)

  defp reads(text) when is_binary(text) do
    if String.contains?(text, "${provided."),
      do: Regex.scan(@template, text, capture: :all_but_first) |> Enum.map(&hd/1),
      else: []
  end

  defp reads(_other), do: []
end
