defmodule AlterneraProxy.Pipelines.Flow do
  @moduledoc """
  A pipeline's steps: three sections, **Before**, **Implementation** and
  **After**, plus **On error** (`Pipelines.Node` trees under the keys
  `before`, `implementation`, `after` and `on_error`).

    * Before runs on the request.
    * Implementation says where the response comes from: a single pivot
      step, **Continue** (`Plugins.Continue`: the next matched pipeline,
      then the upstream) or **Upstream** (`Plugins.Upstream`: the site's
      upstream now, the matched set ends), optionally as the only step of
      a Try whose catches handle what fails behind it; or the pipeline's
      own steps, which make the response (`Pipelines.Runner`: response
      targets, else the last producing step's output; nothing is
      `no_response`) and end the matched set.
    * After runs on the response, whichever made it.

  A pivot stands nowhere else (`Pipelines.FlowCheck` refuses it on a
  write). `split/1` gives the runner's view: the request side, the pivot,
  the own implementation steps and the response side.

  `from_legacy/3` converts the shape pipelines had before the sections
  (`on_receive`, `on_send`, `continue`), with the table the data
  migration applies (`priv/repo/migrations/*_pipeline_before_implementation_after.exs`):

    * `continue: true` → Before `on_receive`, Implementation `[Continue]`,
      After `on_send`
    * `continue: false`, a site with an upstream → the same with
      `[Upstream]`
    * `continue: false`, an answer-only site → Implementation
      `on_receive`, After `on_send`

  A called pipeline needs no row of its own: a Call skips a callee's
  pivot.

  Import and the version reader share it, so the three agree.
  """

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxy.Pipelines.Step

  @step_keys [:before, :implementation, :after]
  @keys @step_keys ++ [:on_error]
  @names Enum.map(@keys, &Atom.to_string/1)
  @pivot_plugins %{"continue" => :continue, "upstream" => :upstream}
  @legacy_keys ~w(on_receive on_send continue)
  # The atom of each key the shape before the sections may carry; a literal
  # table, so no key reaching these readers becomes an atom.
  @legacy_atoms %{
    "on_receive" => :on_receive,
    "on_send" => :on_send,
    "continue" => :continue,
    "on_error" => :on_error
  }

  @type side :: :request | :implementation | :response | :on_error
  @type pivot :: %{
          kind: :continue | :upstream,
          id: String.t() | nil,
          in_try: map() | nil,
          in_cache: map() | nil
        }
  @type split :: %{request: [map()], pivot: pivot() | nil, own: [map()], response: [map()]}

  @doc "The keys a pipeline's steps are stored under, as atoms (the three sections and On error)."
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc "The keys a pipeline's steps are stored under, as stored."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "The three sections, without On error."
  @spec step_keys() :: [atom()]
  def step_keys, do: @step_keys

  @doc "The plugin ids of the pivot steps."
  @spec pivot_plugins() :: [String.t()]
  def pivot_plugins, do: Map.keys(@pivot_plugins)

  @doc """
  A list from a pipeline or a map (a section or `:on_error`, atom or
  string keys); `[]` when absent.
  """
  @spec get(map(), atom()) :: [map()]
  def get(map, key) when is_map(map) and key in @keys do
    case Map.get(map, key, Map.get(map, Atom.to_string(key))) do
      list when is_list(list) -> list
      _none -> []
    end
  end

  @doc "The sections of a pipeline or map, string-keyed (`get/2` each), On error included."
  @spec sections(map()) :: %{String.t() => [map()]}
  def sections(map) when is_map(map), do: Map.new(@keys, &{Atom.to_string(&1), get(map, &1)})

  @doc "Whether a map holds any of the section keys (atom or string)."
  @spec sectioned?(term()) :: boolean()
  def sectioned?(map) when is_map(map),
    do: Enum.any?(@step_keys, &(Map.has_key?(map, &1) or Map.has_key?(map, Atom.to_string(&1))))

  def sectioned?(_other), do: false

  @doc "Whether a node is an enabled pivot step."
  @spec pivot?(map()) :: boolean()
  def pivot?(node) when is_map(node), do: kind(node) != nil
  def pivot?(_node), do: false

  @doc "The kind of a node's pivot plugin, or nil (a disabled pivot is none)."
  @spec kind(map()) :: :continue | :upstream | nil
  def kind(node) when is_map(node) do
    if Node.type(node) == :step and not Node.disabled?(node),
      do: Map.get(@pivot_plugins, to_string(plugin(node))),
      else: nil
  end

  def kind(_node), do: nil

  @doc """
  The kind of a pipeline's pivot (its Implementation's), or nil: a map
  with the sections, or an Implementation list.
  """
  @spec pivot_kind(map() | [map()] | nil) :: :continue | :upstream | nil
  def pivot_kind(nil), do: nil
  def pivot_kind(map) when is_map(map), do: pivot_kind(get(map, :implementation))

  def pivot_kind(implementation) when is_list(implementation) do
    case pivot_of_implementation(implementation) do
      %{kind: kind} -> kind
      nil -> nil
    end
  end

  @doc """
  The Implementation a new pipeline starts with, by where its requests
  come in (`Pipelines.SiteUpstream.site/3`):

    * `:forward` (the forward proxy): `[Upstream]`. The first matching
      pipeline answers for the request, as with Continue Processing off,
      so a new pipeline does not draw a broader one in after it;
    * `:reverse` (a site with an upstream): `[Continue]`, so it takes its
      place among the site's layered pipelines;
    * `:answer_only`: empty, its own steps are to make the response.
  """
  @spec default_implementation(SiteUpstream.site()) :: [map()]
  def default_implementation(:forward), do: [pivot_node("upstream")]
  def default_implementation(:reverse), do: [pivot_node("continue")]
  def default_implementation(:answer_only), do: []

  @doc "The sections a new pipeline starts with (`default_implementation/1`, the others empty)."
  @spec default_sections(SiteUpstream.site()) :: %{String.t() => [map()]}
  def default_sections(site),
    do: %{
      "before" => [],
      "implementation" => default_implementation(site),
      "after" => [],
      "on_error" => []
    }

  defp pivot_node(plugin), do: %{"id" => plugin, "plugin" => plugin, "settings" => %{}}

  @doc """
  Whether a pipeline's sections are a default (`default_sections/1`) left
  as they were: nothing but a pivot with its default id in
  Implementation, or nothing at all. The editor follows the host pattern
  with such a pipeline and leaves an edited one alone.
  """
  @spec default?(map()) :: boolean()
  def default?(map) when is_map(map) do
    get(map, :before) == [] and get(map, :after) == [] and get(map, :on_error) == [] and
      default_implementation?(get(map, :implementation))
  end

  defp default_implementation?([]), do: true

  defp default_implementation?([%{"plugin" => plugin, "id" => plugin} = node])
       when plugin in ["continue", "upstream"],
       do:
         Map.get(node, "settings", %{}) == %{} and
           Map.drop(node, ["id", "plugin", "settings"]) == %{}

  defp default_implementation?(_implementation), do: false

  @doc """
  The runner's view of a pipeline's sections: Before (`request`), the
  pivot, the Implementation's own steps when it holds no pivot (`own`,
  else `[]`) and After (`response`). A pivot alone in a Try is the pivot,
  with the Try as its `in_try` (its catches run when a failure surfaces
  at the pivot); an Upstream alone in a cache (the response cache, spec
  062 S3), with the cache as its `in_cache`, the cache alone in a Try
  too. Takes stored or prepared nodes, under section keys.
  """
  @spec split(map()) :: split()
  def split(map) when is_map(map) do
    implementation = get(map, :implementation)
    pivot = pivot_of_implementation(implementation)

    %{
      request: get(map, :before),
      pivot: pivot,
      own: if(pivot, do: [], else: implementation),
      response: get(map, :after)
    }
  end

  # The pivot of an Implementation: its first node, when that is a pivot
  # or a Try around one alone (`FlowCheck` refuses anything beside it).
  defp pivot_of_implementation([node | _rest]) when is_map(node) do
    cond do
      pivot?(node) ->
        %{kind: kind(node), id: Node.id(node), in_try: nil, in_cache: nil}

      pivot_cache?(node) ->
        [step] = try_steps(node)
        %{kind: kind(step), id: Node.id(step), in_try: nil, in_cache: node}

      pivot_try?(node) ->
        [inner] = try_steps(node)

        if pivot_cache?(inner) do
          [step] = try_steps(inner)
          %{kind: kind(step), id: Node.id(step), in_try: node, in_cache: inner}
        else
          %{kind: kind(inner), id: Node.id(inner), in_try: node, in_cache: nil}
        end

      true ->
        nil
    end
  end

  defp pivot_of_implementation(_implementation), do: nil

  @doc "Whether a node is a Try whose only step is a pivot, or a cache around one (`pivot_cache?/1`)."
  @spec pivot_try?(map()) :: boolean()
  def pivot_try?(node) when is_map(node) do
    Node.type(node) == :try and not Node.disabled?(node) and
      match?([step] when is_map(step), try_steps(node)) and
      (pivot?(hd(try_steps(node))) or pivot_cache?(hd(try_steps(node))))
  end

  def pivot_try?(_node), do: false

  @doc """
  Whether a node is a cache whose only step is an Upstream: the response
  cache (spec 062 S3). A disabled one is still the pivot's place: its
  Upstream runs, uncached.
  """
  @spec pivot_cache?(map()) :: boolean()
  def pivot_cache?(node) when is_map(node) do
    Node.type(node) == :cache and match?([step] when is_map(step), try_steps(node)) and
      kind(hd(try_steps(node))) == :upstream
  end

  def pivot_cache?(_node), do: false

  defp try_steps(node) do
    case Map.get(node, "steps", Map.get(node, :steps)) do
      list when is_list(list) -> list
      _none -> []
    end
  end

  defp plugin(node), do: Map.get(node, "plugin", Map.get(node, :plugin))

  @doc """
  Cuts one list with a pivot step in it into the sections: the nodes
  above the first pivot (or Try around one) are Before, the pivot is
  Implementation, the nodes below are After; a list without a pivot is
  all Implementation. For callers that write a pipeline as one list.
  """
  @spec from_list([map()]) :: %{String.t() => [map()]}
  def from_list(nodes) when is_list(nodes) do
    case Enum.find_index(nodes, &(pivot?(&1) or pivot_try?(&1))) do
      nil ->
        %{"before" => [], "implementation" => nodes, "after" => []}

      index ->
        {before, [pivot | after_nodes]} = Enum.split(nodes, index)
        %{"before" => before, "implementation" => [pivot], "after" => after_nodes}
    end
  end

  @doc """
  The side a node of a pipeline stands on, by id: `:request` in Before,
  `:pivot` for the pivot or the Try around it, `:implementation` for the
  own steps, `:response` in After. A nested node takes its top-level
  ancestor's side. nil for an id no section holds.
  """
  @spec side_of(map(), String.t()) :: :request | :pivot | :implementation | :response | nil
  def side_of(map, id) when is_map(map) do
    %{request: request, pivot: pivot, own: own, response: response} = split(map)

    cond do
      holds?(request, id) -> :request
      pivot && pivot_holds?(pivot, id) -> :pivot
      holds?(own, id) -> :implementation
      holds?(response, id) -> :response
      true -> nil
    end
  end

  defp holds?(nodes, id), do: id in Node.ids(nodes)

  defp pivot_holds?(pivot, id) do
    pivot.id == id or (pivot.in_try != nil and Node.id(pivot.in_try) == id) or
      (Map.get(pivot, :in_cache) != nil and Node.id(pivot.in_cache) == id)
  end

  @doc """
  Every node of a pipeline's sections and On error and below, depth first,
  as `{node, path, side}`: the path under its section's key
  (`Node.flatten/3`: `before/0`, `implementation/0/try/0`), the side
  `:request`, `:pivot` (the pivot and the Try around it),
  `:implementation`, `:response` or `:on_error`.
  """
  @spec flatten_sided(map()) :: [{map(), String.t(), side() | :pivot}]
  def flatten_sided(pipeline) when is_map(pipeline) do
    pivot? = split(pipeline).pivot != nil

    [
      {:before, :request},
      {:implementation, if(pivot?, do: :pivot, else: :implementation)},
      {:after, :response},
      {:on_error, :on_error}
    ]
    |> Enum.flat_map(fn {key, side} ->
      pipeline
      |> get(key)
      |> Node.flatten(Atom.to_string(key))
      |> Enum.filter(fn {node, _path} -> is_map(node) end)
      |> Enum.map(fn {node, path} -> {node, path, side} end)
    end)
  end

  @doc """
  The direction a side's steps run in: `"request"` in Before, `"answer"`
  for the own Implementation steps (they may write the response they
  make), `"response"` in After; nil for On error, whose steps take the
  phase of the error they handle, and the pivot.
  """
  @spec direction(side() | :pivot) :: String.t() | nil
  def direction(:request), do: "request"
  def direction(:implementation), do: "answer"
  def direction(:response), do: "response"
  def direction(_side), do: nil

  @doc "The side of a section key: Before `:request`, Implementation `:implementation`, After `:response`."
  @spec section_side(atom() | String.t()) :: side()
  def section_side(key) when key in [:before, "before"], do: :request
  def section_side(key) when key in [:implementation, "implementation"], do: :implementation
  def section_side(key) when key in [:after, "after"], do: :response
  def section_side(_key), do: :on_error

  @doc """
  Whether a map carries the shape before the sections: any of
  `on_receive`, `on_send` or `continue` and no section.
  """
  @spec legacy?(term()) :: boolean()
  def legacy?(map) when is_map(map) do
    not sectioned?(map) and
      Enum.any?(
        @legacy_keys,
        &(Map.has_key?(map, &1) or Map.has_key?(map, Map.fetch!(@legacy_atoms, &1)))
      )
  end

  def legacy?(_other), do: false

  @doc """
  Converts the shape before the sections (`on_receive`, `on_send`,
  `continue`, atom or string keys) into string-keyed sections with the
  migration's table. `upstream?` says whether the pipeline's site has an
  upstream (the forward proxy always has one). The inserted pivot gets
  the id `continue` or `upstream`, or the next free `<plugin>-<n>` when a
  step already uses it. A map that already has sections passes through
  (`sections/1`).
  """
  @spec from_legacy(map(), boolean()) :: %{String.t() => [map()]}
  def from_legacy(map, upstream?) when is_map(map) do
    if sectioned?(map) do
      sections(map)
    else
      on_receive = legacy_list(map, "on_receive")
      on_send = legacy_list(map, "on_send")
      on_error = legacy_list(map, "on_error")
      continue? = legacy_get(map, "continue") == true
      taken = on_receive ++ on_send ++ on_error

      pivot =
        cond do
          continue? -> pivot_step("continue", taken)
          upstream? -> pivot_step("upstream", taken)
          true -> nil
        end

      case pivot do
        nil ->
          %{
            "before" => [],
            "implementation" => on_receive,
            "after" => on_send,
            "on_error" => on_error
          }

        pivot ->
          %{
            "before" => on_receive,
            "implementation" => [pivot],
            "after" => on_send,
            "on_error" => on_error
          }
      end
    end
  end

  defp legacy_list(map, key) do
    case legacy_get(map, key) do
      list when is_list(list) -> list
      _none -> []
    end
  end

  defp legacy_get(map, key), do: Map.get(map, key, Map.get(map, Map.fetch!(@legacy_atoms, key)))

  defp pivot_step(plugin, nodes) do
    taken = Node.ids(nodes)
    id = if plugin in taken, do: Step.default_id(plugin, taken), else: plugin
    %{"id" => id, "plugin" => plugin, "settings" => %{}}
  end

  @doc """
  The pipelines `nodes` (stored nodes, any depth) call: the trimmed
  `pipeline_id` of each Call step and each literal name a Script passes
  to `pipeline.call` (`script_call_targets/1`; `Pipelines.Callers` reads
  them the same way). An id or a name.
  """
  @spec call_targets([map()]) :: [String.t()]
  def call_targets(nodes) do
    nodes
    |> Node.steps_in()
    |> Enum.flat_map(fn
      %{"plugin" => plugin, "settings" => %{"pipeline_id" => id}}
      when plugin in ["call", "for_each"] and is_binary(id) ->
        [String.trim(id)]

      %{"plugin" => "script", "settings" => %{"source" => source}} when is_binary(source) ->
        script_call_targets(source)

      _other ->
        []
    end)
  end

  # `pipeline.call("x")`, or the function passed on with its name as the
  # next argument: `pcall(pipeline.call, "x", inputs)`. In either quote.
  @lua_pipeline_call ~r/pipeline\.call\s*[(,]\s*(?:"([^"\\\n]*)"|'([^'\\\n]*)')/

  @doc """
  The literal names a Lua source passes to `pipeline.call`, called directly
  or through `pcall`, each once in the order of the source. A name the
  script builds at run time cannot be seen.
  """
  @spec script_call_targets(String.t()) :: [String.t()]
  def script_call_targets(source) do
    Regex.scan(@lua_pipeline_call, source, capture: :all_but_first)
    |> Enum.map(fn match -> Enum.find(match, &(&1 != "")) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  A stored version's `changes` with the steps in sections: one written
  before them (`on_receive`, `on_send`, `continue`) is converted
  (`from_legacy/3`) and loses the old keys; one written after passes
  through. Versions keep their stored shape; every reader that compares
  or restores one goes through this.
  """
  @spec version_changes(map(), boolean()) :: map()
  def version_changes(changes, upstream?) when is_map(changes) do
    if legacy?(changes) do
      converted = from_legacy(changes, upstream?)

      changes
      |> Map.drop(@legacy_keys ++ Enum.map(@legacy_keys, &Map.fetch!(@legacy_atoms, &1)))
      |> Map.drop([:on_error])
      |> Map.merge(converted)
    else
      changes
    end
  end
end
