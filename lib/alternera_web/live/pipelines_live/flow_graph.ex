defmodule AlterneraWeb.PipelinesLive.FlowGraph do
  @moduledoc """
  A pipeline's steps as the flow view draws them (`PipelinesLive.Flow`):
  the sections Before, Implementation and After in flow order, and On
  error apart, each a list of nodes built from the stored step tree
  (`Pipelines.Flow`, `Pipelines.Node`). Pure: no socket, no database.

  Every node has a `path` (`Pipelines.Node`'s path convention under its
  section's name: `"before/2/branch:0/1"`), unique across the flow, which
  the view uses as its DOM id and selection key. A node is

    * a step: `%{kind: :step, id, name, summary, description, disabled?,
      pivot?, continue?, plugin, settings, calls, note, pair, lanes: []}`;
      `pair` is `%{role: :opener | :close, id}` for a step that opens the
      rest of the exchange and for its Close, `id` the opener's, which
      both show (`ExchangePairs`), nil for any other node;
      `lanes` is empty but for a For each that holds its own steps, which
      is a step (its details open its editor) drawn with one lane;
      `continue?` marks the Continue step the next matched pipeline runs
      in; `step_id` is the id the pipeline stores (nil for a node saved
      before step ids, whose `id` is `Step.display_id/2`'s stand-in), the
      one a link into the editor names; `on_error` (`"fail"` or
      `"continue"`) and `timeout_ms` are a step's policy. `name` is the plugin's
      name, `summary` its `describe/1` of the settings, `calls` the id of
      the pipeline a Call step runs (nil otherwise), `output_keys` the
      keys its keyed outputs are known to give (`%{output, key}`, from the
      plugin's `output_keys/1`: a Script's declared named values), `note` says why a step
      does nothing (`"disabled"`, `"not installed"`);
      `context` is what the node itself does with context
      (`ContextRefs.node_use/1`), read here, from the pipeline the flow
      is built from, so a frame's nodes carry that frame's own;
    * a container (`:choice`, `:try`, `:cache`, `:throttle`,
      `:circuit_breaker`) with the same keys and
      `lanes`, each `%{label, title, nodes, list, pivot_list?, branch}`: a
      choice's branches then Otherwise, a try's body then its catches, a
      cache's, throttle's or circuit breaker's steps. `branch` is a choice branch's place among the
      branches (nil for every other lane): the order the flow's edit mode
      moves them in.

  Every section and lane names the list it draws (`list`: the section's
  name, or the container's path and the lane, `"implementation/0/branch:1"`,
  `".../otherwise"`, `".../try"`, `".../catch:0"`, `".../cache"`, `".../throttle"`,
  `".../circuit_breaker"`, `".../each"`), under
  the same scope as its nodes: where the flow's edit mode adds and moves
  steps (`FlowEditing`). `pivot_list?` marks a list holding the step the
  response comes from, which holds nothing else.

  The view lays the nodes out with nested flexbox, so the model carries no
  positions: the orientation is a class on the canvas.
  """

  alias Alternera.Pipelines.ContextRefs
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PluginSwitches
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepKinds
  alias AlterneraWeb.PipelinesLive.Editor.Sections
  alias AlterneraWeb.PipelinesLive.EditorTree
  alias AlterneraWeb.PipelinesLive.ExchangePairs
  alias AlterneraWeb.PipelinesLive.GuardText

  @type lane :: %{
          label: String.t(),
          title: String.t() | nil,
          nodes: [view_node()],
          list: String.t(),
          pivot_list?: boolean(),
          branch: non_neg_integer() | nil
        }
  @type view_node :: %{
          kind: :step | :choice | :try | :cache | :throttle | :circuit_breaker | :around,
          path: String.t(),
          id: String.t(),
          name: String.t(),
          summary: String.t() | nil,
          description: String.t() | nil,
          disabled?: boolean(),
          pivot?: boolean(),
          continue?: boolean(),
          step_id: String.t() | nil,
          on_error: String.t() | nil,
          timeout_ms: integer() | nil,
          plugin: String.t() | nil,
          calls: String.t() | nil,
          script_calls: [String.t()],
          output_keys: [%{output: String.t(), key: String.t()}],
          settings: map() | nil,
          note: String.t() | nil,
          pair: %{role: :opener | :close, id: String.t()} | nil,
          context: ContextRefs.context_use(),
          lanes: [lane()]
        }
  @type section :: %{
          key: atom(),
          label: String.t(),
          nodes: [view_node()],
          list: String.t(),
          pivot_list?: boolean()
        }
  @type t :: %{sections: [section()], on_error: section()}

  # A condition's value longer than this is cut in a lane label; the
  # lane's title carries it whole.
  @max_value_length 24

  @doc """
  The flow of a pipeline (or any map holding the section keys).

  `scope:` prefixes every node's path (`"w0:before/1"`), so the flows of
  several pipelines drawn together (a pipeline inside its wrappers) keep
  their paths apart.
  """
  @spec build(map(), keyword()) :: t()
  def build(pipeline, opts \\ []) when is_map(pipeline) do
    prefix =
      case Keyword.get(opts, :scope) do
        nil -> ""
        scope -> "#{scope}:"
      end

    sections = Enum.map(Flow.step_keys(), &section(&1, pipeline, prefix))

    %{sections: sections, on_error: section(:on_error, pipeline, prefix)}
    |> mark_switched_off(Keyword.get(opts, :tenant_id) || field(pipeline, :tenant_id))
  end

  # A step whose plugin is turned off for the pipeline's tenant
  # (`PluginSwitches`) is drawn inactive with the reason as its note; it
  # stays as stored and runs again once the plugin is turned back on.
  defp mark_switched_off(flow, tenant_id) do
    %{
      sections: Enum.map(flow.sections, &switched_off_section(&1, tenant_id)),
      on_error: switched_off_section(flow.on_error, tenant_id)
    }
  end

  defp switched_off_section(%{nodes: nodes} = section, tenant_id),
    do: %{section | nodes: Enum.map(nodes, &switched_off_node(&1, tenant_id))}

  defp switched_off_node(node, tenant_id) do
    node = %{node | lanes: Enum.map(node.lanes, &switched_off_section(&1, tenant_id))}

    with %{kind: :step, plugin: plugin, note: nil} when is_binary(plugin) <- node,
         reason when reason != nil <- PluginSwitches.off_reason(plugin, tenant_id) do
      %{node | note: PluginSwitches.reason_text(reason)}
    else
      _on -> node
    end
  end

  @doc "The node at this path, at any depth of the flow and On error, or nil."
  @spec find(t(), String.t()) :: view_node() | nil
  def find(flow, path), do: find_where(flow, &(&1.path == path))

  @doc "Every node, at any depth, in the flow's order, On error last."
  @spec all_nodes(t()) :: [view_node()]
  def all_nodes(%{sections: sections, on_error: on_error}),
    do: Enum.flat_map(sections ++ [on_error], &with_lanes(&1.nodes))

  @doc """
  The brackets the canvas draws between an opener in Before and its Close
  in After (`pair`), one per pair whose halves both stand at the top of
  their section in the same scope (a pipeline drawn among its wrappers
  keeps its own pairs). `key` is the scope and the opener's id, unique on
  the canvas; `from` and `to` are the two halves' paths. `level` counts
  the pairs inside this one, so an outer bracket is drawn further out than
  the ones it holds (the Closes stand in mirror order). An opener without
  its Close draws none.
  """
  @spec pair_lines(t()) :: [
          %{
            key: String.t(),
            id: String.t(),
            from: String.t(),
            to: String.t(),
            level: non_neg_integer()
          }
        ]
  def pair_lines(flow) do
    ends =
      flow
      |> all_nodes()
      |> Enum.flat_map(fn node ->
        with %{role: role, id: id} <- Map.get(node, :pair),
             [_, scope, section, index] <-
               Regex.run(~r{\A(?:(.*):)?(before|after)/(\d+)\z}, node.path) do
          [{role, section, {scope, id}, String.to_integer(index), node.path}]
        else
          _other -> []
        end
      end)

    closes =
      Enum.reduce(ends, %{}, fn
        {:close, "after", key, index, path}, acc -> Map.put_new(acc, key, {index, path})
        _other, acc -> acc
      end)

    pairs =
      for {:opener, "before", {scope, id} = key, opener_index, from} <- ends,
          {close_index, to} <- [Map.get(closes, key)] do
        %{scope: scope, id: id, opener: opener_index, close: close_index, from: from, to: to}
      end

    pairs
    |> Enum.group_by(& &1.scope)
    |> Enum.flat_map(fn {_scope, scoped} -> levels(scoped) end)
    |> Enum.sort_by(&{&1.scope, &1.opener})
    |> Enum.map(fn pair ->
      %{
        key: if(pair.scope in [nil, ""], do: pair.id, else: "#{pair.scope}:#{pair.id}"),
        id: pair.id,
        from: pair.from,
        to: pair.to,
        level: pair.level
      }
    end)
  end

  # Inner pairs first (the shorter span: a later opener, an earlier
  # Close): a pair goes one level past every pair inside it, and past any
  # it crosses (Closes out of mirror order, written by hand) on the level
  # it would share.
  defp levels(pairs) do
    pairs
    |> Enum.sort_by(&(-&1.opener + &1.close))
    |> Enum.reduce([], fn pair, placed ->
      inside = for other <- placed, inside?(other, pair), do: other.level
      crossing = for other <- placed, not inside?(other, pair), do: other.level
      start = if inside == [], do: 0, else: Enum.max(inside) + 1
      level = Enum.find(Stream.iterate(start, &(&1 + 1)), &(&1 not in crossing))
      [Map.put(pair, :level, level) | placed]
    end)
  end

  # Every Before step and After step lies between an opener and its Close,
  # so two pairs always overlap: one holds the other, or they cross.
  defp inside?(inner, outer), do: inner.opener > outer.opener and inner.close < outer.close

  defp with_lanes(nodes) do
    Enum.flat_map(nodes, fn node ->
      [node | Enum.flat_map(node.lanes, &with_lanes(&1.nodes))]
    end)
  end

  @doc "The step with this id, at any depth of the flow and On error, or nil."
  @spec find_by_id(t(), String.t()) :: view_node() | nil
  def find_by_id(flow, id), do: find_where(flow, &(Map.get(&1, :id) == id))

  @doc "The pipeline's Upstream step, or nil when it answers some other way."
  @spec find_upstream(map()) :: map() | nil
  def find_upstream(flow),
    do: find_where(flow, &(&1.kind == :step and &1.pivot? and &1.plugin == "upstream"))

  defp find_where(%{sections: sections, on_error: on_error}, match?) do
    Enum.find_value([on_error | sections], &find_in(&1.nodes, match?))
  end

  defp find_in(nodes, match?) do
    Enum.find_value(nodes, fn node ->
      if match?.(node),
        do: node,
        else: Enum.find_value(node.lanes, &find_in(&1.nodes, match?))
    end)
  end

  @doc "The ids of the pipelines the flow's Call steps run, at any depth."
  @spec called_ids(t()) :: [String.t()]
  def called_ids(%{sections: sections, on_error: on_error}) do
    [on_error | sections]
    |> Enum.flat_map(&collect_calls(&1.nodes))
    |> Enum.uniq()
  end

  @doc """
  What the flow's Script steps name to `pipeline.call`, at any depth: an id
  or a name each.
  """
  @spec script_targets(t()) :: [String.t()]
  def script_targets(%{sections: sections, on_error: on_error}) do
    [on_error | sections]
    |> Enum.flat_map(&collect_script_calls(&1.nodes))
    |> Enum.uniq()
  end

  defp collect_script_calls(nodes) do
    Enum.flat_map(nodes, fn node ->
      node.script_calls ++ Enum.flat_map(node.lanes, &collect_script_calls(&1.nodes))
    end)
  end

  @doc """
  Every Call step of the flow, at any depth, as `{path, called pipeline
  id}`, in walk order.
  """
  @spec call_nodes(t()) :: [{String.t(), String.t()}]
  def call_nodes(%{sections: sections, on_error: on_error}) do
    Enum.flat_map(sections ++ [on_error], &call_nodes_in(&1.nodes))
  end

  defp call_nodes_in(nodes) do
    Enum.flat_map(nodes, fn node ->
      own = if node.calls, do: [{node.path, node.calls}], else: []
      own ++ Enum.flat_map(node.lanes, &call_nodes_in(&1.nodes))
    end)
  end

  @doc """
  Every callee the flow can draw inside a step, at any depth, as `{key,
  target}` in walk order: a Call step's (and a For each's) under its own
  path with the called pipeline's id, and each pipeline a Script names to
  `pipeline.call` under `script_call_key/2`, with the id or name the
  script wrote. The key is what `FlowState`'s `calls` holds the callee's
  frame by.
  """
  @spec callee_nodes(t()) :: [{String.t(), String.t()}]
  def callee_nodes(%{sections: sections, on_error: on_error}) do
    Enum.flat_map(sections ++ [on_error], &callee_nodes_in(&1.nodes))
  end

  defp callee_nodes_in(nodes) do
    Enum.flat_map(nodes, fn node ->
      own = if node.calls, do: [{node.path, node.calls}], else: []

      scripted =
        node.script_calls
        |> Enum.with_index()
        |> Enum.map(fn {target, index} -> {script_call_key(node.path, index), target} end)

      own ++ scripted ++ Enum.flat_map(node.lanes, &callee_nodes_in(&1.nodes))
    end)
  end

  @doc """
  The key of the `index`th pipeline a Script step at `path` calls: the
  step's path and `#index`. No step path holds a `#`.
  """
  @spec script_call_key(String.t(), non_neg_integer()) :: String.t()
  def script_call_key(path, index), do: "#{path}##{index}"

  @doc """
  The path of the step a callee key (`callee_nodes/1`) belongs to: a Call
  step's key is its path, a Script's callee's is the Script's path.
  """
  @spec callee_owner(String.t()) :: String.t()
  def callee_owner(key), do: key |> String.split("#", parts: 2) |> hd()

  @doc """
  The callees a Script step at `path` ran, drawn in `calls` (`FlowState`'s
  frames by key), as `{scope, steps}`: the steps of the last call the
  step's recorded `entries` (one per `pipeline.call`) made to that frame's
  pipeline. A frame the script did not call is left out.
  """
  @spec script_callee_runs(map(), String.t(), [map()]) :: [{String.t(), [map()]}]
  def script_callee_runs(calls, path, entries) do
    for {key, %{scope: scope, pipeline: pipeline}} <- calls,
        key != path,
        callee_owner(key) == path,
        steps = last_call_steps(entries, to_string(pipeline.id)),
        steps != [],
        do: {scope, steps}
  end

  defp last_call_steps(entries, pipeline_id) do
    entries
    |> Enum.filter(&(is_map(&1) and to_string(entry_pipeline(&1)) == pipeline_id))
    |> List.last()
    |> case do
      nil -> []
      entry -> entry |> entry_field(:calls) |> List.wrap() |> Enum.filter(&is_map/1)
    end
  end

  defp entry_pipeline(entry) do
    case entry_field(entry, :summary) do
      %{} = summary -> entry_field(summary, :pipeline_id)
      _none -> nil
    end
  end

  defp entry_field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp collect_calls(nodes) do
    Enum.flat_map(nodes, fn node ->
      own = if node.calls, do: [node.calls], else: []
      own ++ Enum.flat_map(node.lanes, &collect_calls(&1.nodes))
    end)
  end

  defp section(key, pipeline, prefix) do
    nodes =
      pipeline
      |> Flow.get(key)
      |> Enum.filter(&is_map/1)
      |> Enum.with_index()
      |> Enum.map(fn {node, index} ->
        view_node(node, index + 1, key, "#{prefix}#{key}/#{index}")
      end)

    %{
      key: key,
      label: section_label(key),
      nodes: nodes,
      list: "#{prefix}#{key}",
      pivot_list?: Enum.any?(nodes, & &1.pivot?)
    }
  end

  defp section_label(:before), do: "Before"
  defp section_label(:implementation), do: "Implementation"
  defp section_label(:after), do: "After"
  defp section_label(:on_error), do: "On error"

  defp view_node(node, position, section, path) when is_map(node) do
    disabled? = Node.disabled?(node)

    base = %{
      kind: Node.type(node),
      path: path,
      id: Node.id(node) || Step.display_id(node, position),
      description: Step.description(node),
      disabled?: disabled?,
      pivot?: pivot?(node, section),
      plugin: nil,
      continue?: false,
      step_id: Node.id(node),
      on_error: nil,
      timeout_ms: nil,
      calls: nil,
      script_calls: [],
      output_keys: [],
      settings: nil,
      note: if(disabled?, do: "disabled"),
      pair: nil,
      context: ContextRefs.node_use(node),
      lanes: []
    }

    case base.kind do
      :step ->
        base
        |> Map.merge(step_fields(node, disabled?, path))
        |> Map.merge(%{
          pair: pair(node),
          continue?: continue?(node, section),
          on_error: Step.policy(node),
          timeout_ms: field(node, :timeout_ms),
          lanes: inline_lanes(node, path)
        })

      :choice ->
        Map.merge(base, %{name: "Choice", summary: nil, lanes: choice_lanes(node, path)})

      :try ->
        Map.merge(base, %{name: "Try", summary: nil, lanes: try_lanes(node, path, base.pivot?)})

      :cache ->
        Map.merge(base, %{
          name: "Cache",
          summary: cache_summary(Node.with_settings_inline(node)),
          lanes: cache_lanes(node, path, base.pivot?)
        })

      guard when guard in [:throttle, :circuit_breaker] ->
        Map.merge(base, %{
          name: GuardText.name(guard),
          summary: GuardText.summary(guard, stringify(node)),
          lanes: [lane("Steps", nil, field(node, :steps), "#{path}/#{guard}")]
        })

      # An around container whose plugin holds nothing here: FlowCheck
      # refuses it, the graph still draws what it holds.
      :around ->
        Map.merge(base, %{
          name: to_string(field(node, :plugin) || "Around"),
          summary: "Plugin not installed",
          note: "not installed",
          lanes: [lane("Steps", nil, field(node, :steps), "#{path}/around")]
        })
    end
  end

  # A step that opens the rest of the exchange, or the Close of one: the
  # opener's id, which both carry as a badge (`ExchangePairs`).
  defp pair(node) do
    plugin = to_string(Node.step_kind(node))

    cond do
      ExchangePairs.opener?(plugin) and is_binary(Node.id(node)) ->
        %{role: :opener, id: Node.id(node)}

      ExchangePairs.close?(plugin) ->
        case settings(node) do
          %{"of" => of} when is_binary(of) and of != "" -> %{role: :close, id: of}
          _none -> nil
        end

      true ->
        nil
    end
  end

  # The response's source: in Implementation, the pivot step, a Try or a
  # cache around it; inside such a container, the pivot step itself.
  defp pivot?(node, section) when section in [:implementation, :pivot_lane],
    do: Flow.pivot?(node) or Flow.pivot_try?(node) or Flow.pivot_cache?(node)

  defp pivot?(_node, _section), do: false

  # The Continue step the next matched pipeline runs in: where a wrapper's
  # flow holds the pipeline inside it.
  defp continue?(node, section) when section in [:implementation, :pivot_lane],
    do: Flow.kind(node) == :continue

  defp continue?(_node, _section), do: false

  # A step's side is its section, which its stored settings do not carry:
  # a plugin that takes one (`directional: true`) is described with the
  # `direction` its section gives it (`Flow.direction/1`), as the pipelines
  # list does, so a Validate API step in After reads "Checks the response".
  # The section is the path's first segment, after a wrapper's `w0:`; a
  # lane further down has colons of its own ("before/2/branch:0/1").
  defp with_direction(settings, plugin, path) do
    with true <- Map.get(StepKinds.meta(plugin), :directional, false) == true,
         direction when is_binary(direction) <- path_direction(path) do
      Map.put(settings, "direction", direction)
    else
      _none -> settings
    end
  end

  defp path_direction(path) do
    [head | _rest] = String.split(path, "/", parts: 2)
    section = head |> String.split(":") |> List.last()
    section |> Flow.section_side() |> Flow.direction()
  end

  defp step_fields(node, disabled?, path) do
    plugin_id = to_string(Node.step_kind(node))
    settings = node |> settings() |> EditorTree.loop_mode(node)

    case StepKinds.fetch(plugin_id) do
      {:ok, plugin} ->
        %{
          name: StepKinds.meta(plugin).name,
          summary: plugin.describe(with_direction(settings, plugin, path)),
          plugin: plugin_id,
          settings: settings,
          calls: called_pipeline(plugin_id, settings),
          script_calls: script_calls(plugin_id, settings),
          output_keys: output_keys(node, plugin_id, settings),
          note: if(disabled?, do: "disabled")
        }

      :error ->
        %{
          name: plugin_id,
          summary: "Plugin not installed",
          plugin: plugin_id,
          settings: settings,
          note: if(disabled?, do: "disabled", else: "not installed")
        }
    end
  end

  defp called_pipeline(plugin, %{"pipeline_id" => id}) when is_binary(id),
    do: if(plugin in Node.pipeline_steps(), do: id)

  defp called_pipeline(_plugin, _settings), do: nil

  # The keys the step's keyed outputs are known to give (the plugin's
  # `output_keys/1`: a Script's declared named values), as the From picker
  # of a later step offers them.
  defp output_keys(node, plugin_id, settings) do
    case Sections.readable_step(Node.id(node), plugin_id, settings) do
      %{outputs: outputs} ->
        for %{name: output, keys: keys} <- outputs, key <- keys, do: %{output: output, key: key}

      nil ->
        []
    end
  end

  defp script_calls(plugin, settings) do
    StepAnalysis.pipelines_called(%{"plugin" => plugin, "settings" => settings}) || []
  end

  defp choice_lanes(node, path) do
    branches =
      node
      |> field(:branches)
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map(fn {branch, index} ->
        conditions = branch |> field(:when) |> List.wrap()
        full = conditions_text(conditions, :infinity)

        Step.description(branch)
        |> Kernel.||(conditions_text(conditions, @max_value_length))
        |> lane(full, field(branch, :steps), "#{path}/branch:#{index}")
        |> Map.put(:branch, index)
      end)

    case field(node, :otherwise) do
      list when is_list(list) ->
        branches ++ [lane("Otherwise", nil, list, "#{path}/otherwise")]

      _none ->
        branches
    end
  end

  defp try_lanes(node, path, pivot?) do
    catches =
      node
      |> field(:catches)
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map(fn {handler, index} ->
        errors =
          case handler |> field(:errors) |> List.wrap() do
            [] -> "any error"
            types -> Enum.join(types, ", ")
          end

        then = if field(handler, :then) == "propagate", do: ", then propagate", else: ""

        lane(
          "Catch " <> errors,
          "Catch #{errors}#{then}",
          field(handler, :steps),
          "#{path}/catch:#{index}"
        )
      end)

    [lane("Try", nil, field(node, :steps), "#{path}/try", pivot_lane(pivot?)) | catches]
  end

  defp cache_lanes(node, path, pivot?) do
    [lane("On a miss", nil, field(node, :steps), "#{path}/cache", pivot_lane(pivot?))]
  end

  # A list the editor parked (`parked_steps`) goes at the save: no lane for it.
  defp inline_lanes(node, path) do
    if Node.inline_scope?(node),
      do: [
        lane(inline_label(node), nil, field(node, :steps), "#{path}/#{Node.inline_segment(node)}")
      ],
      else: []
  end

  defp inline_label(node) do
    if Node.step_kind(node) == "async", do: "Started", else: "Each element"
  end

  defp pivot_lane(true), do: :pivot_lane
  defp pivot_lane(false), do: :lane

  defp cache_summary(node) do
    [
      case field(node, :key) do
        key when is_binary(key) and key != "" -> "key #{key}"
        _none -> nil
      end,
      case field(node, :ttl) do
        nil -> nil
        "" -> nil
        ttl -> "ttl #{ttl}"
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, ", ")
    end
  end

  defp lane(label, title, list, path, context \\ :lane) do
    nodes = lane_nodes(list, path, context)

    %{
      label: label,
      title: title,
      nodes: nodes,
      list: path,
      pivot_list?: Enum.any?(nodes, & &1.pivot?),
      branch: nil
    }
  end

  defp lane_nodes(list, path, context) do
    list
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.with_index()
    |> Enum.map(fn {node, index} -> view_node(node, index + 1, context, "#{path}/#{index}") end)
  end

  @doc """
  A branch's When as one line: each condition as `type field operator
  value`, `not` before a negated one, joined by `and`; values cut at
  `max` characters (`:infinity` for none). No condition is `always`.
  """
  @spec conditions_text([map()], pos_integer() | :infinity) :: String.t()
  def conditions_text([], _max), do: "always"

  def conditions_text(conditions, max) do
    Enum.map_join(conditions, " and ", &condition_text(&1, max))
  end

  defp condition_text(condition, max) when is_map(condition) do
    value = field(condition, :value) || field(condition, :pattern)

    text =
      [
        field(condition, :type),
        field(condition, :field),
        field(condition, :operator),
        cut(value, max)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map_join(" ", &to_string/1)

    if field(condition, :negate) == true, do: "not " <> text, else: text
  end

  defp condition_text(_condition, _max), do: "?"

  defp cut(nil, _max), do: nil
  defp cut(value, :infinity), do: to_string(value)

  defp cut(value, max) do
    value = to_string(value)
    if String.length(value) > max, do: String.slice(value, 0, max - 1) <> "…", else: value
  end

  defp stringify(node), do: Map.new(node, fn {key, value} -> {to_string(key), value} end)

  defp settings(node) do
    case field(node, :settings) do
      %{} = settings -> settings
      _none -> %{}
    end
  end

  defp field(map, key) when is_map(map), do: Map.get(map, Atom.to_string(key), Map.get(map, key))
  defp field(_other, _key), do: nil
end
