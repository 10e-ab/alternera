defmodule AlterneraProxy.Pipelines.Nesting do
  @moduledoc """
  How a tenant's matched pipelines nest, as the save sees it (spec 059
  part 2, FR-022, Q5, Q9, Q10): which pipelines can run inside a
  wrapper's Continue, which wrap a pipeline, and which inner parameters
  each fills.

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
  parameters some value of which reaches the wrapper (one no ordinary
  value reaches, a number or a plain word, is `:never`: only a parameter
  spelling a word of the wrapper's pattern could), a header or query
  condition of the wrapper, a candidate
  that takes any method or host, and a candidate with no path condition
  inside a wrapper that has one (a catch-all, Q9). The run time is the
  authority (`Pipelines.Runner`); the save warns only about `:matches`.

  `endpoint?/1` says whether a pipeline makes the response (its own
  Implementation, or an Upstream), not a Continue. `outer_fills/1` and
  `outer_writes/2` are the inner parameters a pipeline's To rows (and
  a step's `target`) write, `{"in": "outer", "name": …}`. A wrapper
  reads its own as `input` (`Pipelines.CallInputs`).

  `inside/2` and `wrappers/2` carry the context names each pipeline
  declares (spec 063), which the save checks a pipeline's context reads
  and declarations against (`Changes.ValidateDeclarations`);
  `place_writes_at/3` finds the context writes (place `"context"`).
  """

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk

  @type class :: :matches | :may_match | :never

  @doc "How `candidate` relates to `wrapper`'s match (see the module doc)."
  @spec classify(map(), map()) :: class()
  def classify(wrapper, candidate) do
    w = conditions(wrapper)
    c = conditions(candidate)

    [
      # A private pipeline matches no request: it never wraps one and is
      # never reached around one (it runs only as a call).
      if(Private.private?(wrapper) or Private.private?(candidate), do: :no, else: :yes),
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
    cond do
      Enum.sort(wrapper) == Enum.sort(candidate) ->
        :yes

      path = Enum.find_value(candidate, &literal_path/1) ->
        if path_matches?(wrapper, path), do: :yes, else: :no

      template = Enum.find_value(candidate, &template_path/1) ->
        template_pair(wrapper, template)

      true ->
        :maybe
    end
  end

  # A template with parameters, `/parts/{id}`, read as the paths its
  # parameters take as ordinary values: when neither sample (a number, a
  # word no wrapper names) reaches the wrapper, only a parameter spelling a
  # word of the wrapper's own pattern could (`/parts/health` under a
  # `/health$` wrapper), and the pair is `:no`. Reaching it with a sample
  # proves nothing about every value, so that stays `:maybe`.
  @template_samples ["0", "alternera-nesting-sample"]

  defp template_pair(wrapper, template) do
    if Enum.any?(@template_samples, fn sample ->
         path_matches?(wrapper, String.replace(template, ~r/\{[^}]*\}/, sample))
       end),
       do: :maybe,
       else: :no
  end

  defp path_matches?(wrapper, path) do
    request = %{method: "GET", host: "nesting.invalid", path: path, url: path, headers: %{}}
    Matcher.conditions_match?(%{conditions: wrapper}, request)
  end

  defp literal_path(condition) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value")

    case {Map.get(condition, "operator", "equals"), pattern} do
      {"equals", path} when is_binary(path) -> path
      {"template", path} when is_binary(path) -> unless String.contains?(path, "{"), do: path
      _other -> nil
    end
  end

  defp template_path(condition) do
    case {Map.get(condition, "operator"), Map.get(condition, "pattern")} do
      {"template", path} when is_binary(path) -> path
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
  order, each `%{pipeline, class, endpoint?: true, outer_fills}`.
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
          [
            %{
              pipeline: candidate,
              class: class,
              endpoint?: true,
              outer_fills: outer_fills(candidate)
            }
          ]
      end
    end)
  end

  @doc """
  Every pipeline among `pipelines` that can run inside `wrapper`'s
  Continue, endpoints and the wrappers between (enabled, after it in
  cascade order, not `:never`), in cascade order, each `%{pipeline,
  class, endpoint?, context}` (the context names it declares). A
  pipeline that is not a wrapper has nothing inside.
  """
  @spec inside(map(), [map()]) :: [map()]
  def inside(wrapper, pipelines) do
    if wrapper?(wrapper) do
      pipelines
      |> Enum.filter(&(enabled?(&1) and after?(&1, wrapper)))
      |> Enum.sort_by(&order/1)
      |> Enum.flat_map(fn candidate ->
        case classify(wrapper, candidate) do
          :never ->
            []

          class ->
            [
              %{
                pipeline: candidate,
                class: class,
                endpoint?: endpoint?(candidate),
                context: context_names(candidate)
              }
            ]
        end
      end)
    else
      []
    end
  end

  @doc """
  The pipelines among `pipelines` with a Continue that can wrap
  `pipeline` (enabled, before it in cascade order, not `:never`), in
  cascade order, each `%{pipeline, class, parameters, context}` (its
  inner parameters and the context names it declares).
  """
  @spec wrappers(map(), [map()]) :: [map()]
  def wrappers(pipeline, pipelines) do
    pipelines
    |> Enum.filter(&(enabled?(&1) and after?(pipeline, &1) and wrapper?(&1)))
    |> Enum.sort_by(&order/1)
    |> Enum.flat_map(fn wrapper ->
      case classify(wrapper, pipeline) do
        :never ->
          []

        class ->
          [
            %{
              pipeline: wrapper,
              class: class,
              parameters: inner_parameters(wrapper),
              context: context_names(wrapper)
            }
          ]
      end
    end)
  end

  @doc "The context names `pipeline` declares (`Pipelines.ContextDeclarations`)."
  @spec context_names(map()) :: [String.t()]
  def context_names(pipeline), do: ContextDeclarations.names(Map.get(pipeline, :context))

  @doc """
  A pipeline's inner parameters (kind `inner`), in order: the ones
  the compiler embedded (`:inner_parameters`, a compiled pipeline has no
  `:parameters`), else read from its declaration.
  """
  @spec inner_parameters(map()) :: [map()]
  def inner_parameters(pipeline) do
    Map.get(pipeline, :inner_parameters) ||
      Declarations.inner_parameters(Map.get(pipeline, :parameters))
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

  @doc """
  A pipeline's place in the cascade: its priority (100 when none is set),
  then its name. The cascade runs the lowest first, outer to inner.
  """
  @spec order(map()) :: {integer(), String.t()}
  def order(pipeline), do: {Map.get(pipeline, :priority) || 100, Map.get(pipeline, :name) || ""}

  # -- parameters written for other pipelines ----------------------------------

  @doc "The Outer pipeline parameters `pipeline`'s nodes write, sorted."
  @spec outer_fills(map()) :: [String.t()]
  def outer_fills(pipeline), do: place_fills(pipeline, "outer")

  @doc """
  The Outer pipeline parameters each node of `nodes` writes itself (a To
  row's `to`, a step's `target`), as `{node, names}` for the nodes that
  write any, depth first; `node` is the node's id or its path under
  `section`.
  """
  @spec outer_writes([map()], atom() | String.t()) :: [{String.t(), [String.t()]}]
  def outer_writes(nodes, section), do: place_writes(nodes, section, "outer")

  # The names written to the write-only place `place` (`"outer"`), over all
  # of a pipeline's sections or node by node.
  defp place_fills(pipeline, place) do
    Flow.keys()
    |> Enum.flat_map(&place_writes(Flow.get(pipeline, &1), &1, place))
    |> Enum.flat_map(fn {_node, names} -> names end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp place_writes(nodes, section, place) do
    nodes
    |> place_writes_at(section, place)
    |> Enum.map(fn {node, _path, names} -> {node, names} end)
  end

  @doc """
  As `outer_writes/2` for any write-only place (`"outer"`, `"context"`),
  with each node's path: `{node, path, names}`.
  """
  @spec place_writes_at([map()] | term(), atom() | String.t(), String.t()) ::
          [{String.t(), String.t(), [String.t()]}]
  def place_writes_at(nodes, section, place) do
    nodes
    |> place_sites(section, place, [section])
    |> Enum.chunk_by(& &1.path)
    |> Enum.map(fn [first | _rest] = sites ->
      {first.node, first.path, sites |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.sort()}
    end)
  end

  @doc """
  Every place a node of `nodes` (under `section`, at key path `base`)
  writes a name to `place` itself (a To row's `to`, a step's `target`), in
  the order of `Node.walk/4`: `%{name, node, path, at}`, `node` the node's id
  or its path, `path` its path and `at` the key path to the location.
  """
  @spec place_sites([map()] | term(), atom() | String.t(), String.t(), [term()]) :: [
          %{name: String.t(), node: String.t(), path: String.t(), at: [term()]}
        ]
  def place_sites(nodes, section, place, base) when is_list(nodes) do
    for entry <- Walk.list_nodes(nodes, section, base),
        {name, at} <- own_sites(entry.node, entry.at, place),
        do: %{name: name, node: entry.label, path: entry.path, at: at}
  end

  def place_sites(_other, _section, _place, _base), do: []

  @doc """
  The places `lists` (a pipeline's sections) write an inner parameter of
  the pipelines around (`Pipelines.Refs.Ref`, kind `:inner`): a To row's
  `to` or a step's `target` of `{"in": "outer"}`.
  """
  @spec outer_sites(map()) :: [Ref.t()]
  def outer_sites(lists) when is_map(lists) do
    for section <- Flow.keys(),
        key = Walk.section_key(lists, section),
        key != nil,
        site <- place_sites(Map.fetch!(lists, key), section, "outer", [key]),
        do: %Ref{
          kind: :inner,
          name: site.name,
          section: section,
          node: site.node,
          path: site.at,
          form: :location,
          role: :write
        }
  end

  @doc """
  The names `node` writes to `place` itself, sorted: a container's own
  conditions count, the steps inside it do not.
  """
  @spec own_writes(map(), String.t()) :: [String.t()]
  def own_writes(node, place) when is_map(node),
    do: node |> own_sites([], place) |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

  # The names `node`, at key path `at`, writes to `place` itself, with the
  # key path of each location: a step whole, a container's conditions.
  defp own_sites(node, at, place) when is_map(node) do
    case Node.type(node) do
      :step -> writes(node, at, place)
      :choice -> parts_writes(node, "branches", at, place)
      :try -> parts_writes(node, "catches", at, place)
      :cache -> cache_writes(node, at, place)
      guard when guard in [:throttle, :circuit_breaker, :around] -> []
    end
  end

  defp cache_writes(node, at, place) do
    node
    |> Node.settings()
    |> Map.take(["key", "skip_lookup_when", "store_when"])
    |> writes(at ++ ["settings"], place)
  end

  defp parts_writes(node, key, at, place) do
    case Map.get(node, key) do
      parts when is_list(parts) ->
        parts
        |> Enum.with_index()
        |> Enum.flat_map(fn
          {%{} = part, index} ->
            part |> Map.drop(["steps", :steps]) |> writes(at ++ [key, index], place)

          {other, index} ->
            writes(other, at ++ [key, index], place)
        end)

      _none ->
        []
    end
  end

  defp writes(%{} = map, at, place) when not is_struct(map) do
    Enum.flat_map(map, fn
      {key, %{"in" => ^place, "name" => name}}
      when key in ["to", "target"] and is_binary(name) ->
        [{String.trim(name), at ++ [key]}]

      {key, value} ->
        writes(value, at ++ [key], place)
    end)
  end

  defp writes(list, at, place) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> writes(value, at ++ [index], place) end)
  end

  defp writes(_other, _at, _place), do: []
end
