defmodule AlterneraProxyWeb.PipelinesLive.EditorTree do
  @moduledoc """
  The pipeline editor's state for a pipeline's steps (`Pipelines.Flow`):
  four trees of node maps (`Pipelines.Node`), the sections Before,
  Implementation and After, and On error, held
  the way the editor edits them, and the conversions to and from the stored
  form. Pure: no socket, no database.

  Every node has a `key` that stays with it when it moves, so every event
  addresses a node by key and a step's plugin editor keeps its
  LiveComponent id. A node is one of

    * a step: `%{kind: :step, key, plugin, settings, step_id, description,
      enabled, on_error ("fail" | "continue"), timeout_ms (text as typed),
      collapsed, generated, stored}`;
    * a choice: `%{kind: :choice, key, step_id, description, enabled,
      collapsed, branches: [%{key, step_id, description, conditions, steps}], otherwise: nil |
      [node]}`;
    * a try: `%{kind: :try, key, step_id, description, enabled, collapsed,
      steps: [node], catches: [%{key, errors (text), conditions, steps,
      then}]}`;
    * a cache: `%{kind: :cache, key, step_id, description, enabled,
      collapsed, steps: [node], cache_key, ttl, store, wait_ms (text as
      typed), limits: %{"max_entries" | "max_value_bytes" | "max_bytes" =>
      text}, skip_lookup_when, store_when (conditions), response:
      %{"statuses" => text, "cache_authorized" | "allow_set_cookie" |
      "status_header" => boolean}}`, the response rules stored only on a
      cache around the Upstream step (`pivot_cache?/1`). Its two condition
      lists are edited like a branch's When, each under an owner key of
      its own (`cache_condition_owner/2`, `condition_parts/1`); unlike a
      branch's they are stored without editing ids, as `set_cache` sets
      them whole (`AlterneraProxy.Editing.Document`);
    * a throttle or a circuit breaker: `%{kind: :throttle |
      :circuit_breaker, key, step_id, description, enabled, collapsed,
      steps: [node], guard: %{field => value}}`, its settings
      (`Pipelines.Guards.setting_keys/1`) the name and numbers as text as
      typed and `on` a list, nil when not set;
      `set_guard` sets each (`AlterneraProxy.Editing.Document`).

  A For each or an Async that runs its own steps stays a step
  (`inline_loop?/1`, its settings hold `"inline" => true`) and has a list
  of nodes under `steps`, the list `scope_key/1` names.
  Set back to a pipeline it keeps that list, parked: nothing walks it and
  `to_stored/2` leaves it out, while `to_document/2` keeps it, so the draft
  loses nothing until a save.

  Conditions are held as the condition editor edits them, a map of key to
  condition (`AlterneraProxyWeb.Components.ConditionEditor`); their keys are
  unique across the editor, so an event names a condition by its key alone.

  A list of nodes is named by a list key: a top-level list's name
  (`before`, `implementation`, `after`, `on_error`), a branch's key, `<choice key>/otherwise`, `<try key>/try`, `<cache key>/cache`, `<throttle key>/throttle`, `<breaker key>/circuit_breaker`, `<for each key>/each`, `<async key>/async` or a
  catch's key. `drop` and `insert` take one.

  `info/2` gives every node the step id it has or will get on save
  (`Pipelines.Step.assign_flow_ids/2`, the rule the resource applies)
  and its path (`Pipelines.Node.path/2`), the walk of the stored form being
  the walk of the editor's: one stored node per editor node, in the same
  depth-first order.

  ## Sides

  The steps inside an inline For each or Async run as a called
  pipeline's do, on `Pipelines.Node.inline_side/2` of the step's kind and
  side (`path_side/2`): a loop's on its own side, an Async's on the
  request. Every other node's side is its
  section's (`section_side/2`): Before
  `"request"`, After `"response"`, On error `"on_error"`, and
  Implementation `"answer"` for its own steps (the request side that may
  write the response it makes, `Runner.side_direction/2`), or
  `"response"` when it holds the pivot (a Continue or Upstream step, a
  cache whose only step is an Upstream, or a Try whose only step is
  either, `Pipelines.Flow`): the pivot and the Try around it, whose
  catches run on the response. `side_of/2` and
  `side_of_list/2` give a node's or a list's side as the editor hands it
  to a step's editor.

  The pivot stays in Implementation: `move/4` refuses to move it out, or
  to move another node into an Implementation that holds it.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Step

  @type node_map :: map()
  # The editor's lists by top-level name (`before`, `implementation`,
  # `after`, `on_error`).
  @type sections :: %{String.t() => [node_map()]}

  @pivot_plugins ~w(continue upstream)
  @cache_condition_lists [:skip_lookup_when, :store_when]
  @cache_limits ~w(max_entries max_value_bytes max_bytes)
  # A response cache's yes/no rules (`"response"`), each false by default.
  @cache_rules ~w(cache_authorized allow_set_cookie status_header)

  @doc "The limits a cache takes, as its `limits` object names them."
  @spec cache_limits() :: [String.t()]
  def cache_limits, do: @cache_limits

  @doc "A response cache's yes/no rules, as its `response` object names them."
  @spec cache_rules() :: [String.t()]
  def cache_rules, do: @cache_rules

  @doc "The top-level list names, in order: `before`, `implementation`, `after`, `on_error`."
  @spec section_names() :: [String.t()]
  def section_names, do: Flow.names()

  @doc "A key no other node, branch, catch or condition has."
  @spec new_key(String.t()) :: String.t()
  def new_key(prefix), do: "#{prefix}#{System.unique_integer([:positive])}"

  # ── stored → editor ─────────────────────────────────────────────────────

  @doc """
  The editor's lists from a pipeline (struct or map) with its sections
  and `on_error` (`Flow.get/2`). `skipped` is called with a plugin id and its settings for the
  entries a lenient load skips (the note under a stored step), and the
  side a plugin's settings take (see "Sides").
  """
  @spec from_pipeline(map(), (String.t(), map(), String.t() -> [String.t()])) :: sections()
  def from_pipeline(pipeline, skipped \\ fn _plugin, _settings, _section -> [] end) do
    implementation_side =
      if Flow.pivot_kind(Flow.get(pipeline, :implementation)), do: "response", else: "answer"

    sides = %{
      before: "request",
      implementation: implementation_side,
      after: "response",
      on_error: "on_error"
    }

    Map.new(Flow.keys(), fn key ->
      {Atom.to_string(key),
       editor_nodes(Flow.get(pipeline, key), Map.fetch!(sides, key), skipped)}
    end)
  end

  @doc """
  The editor's sections from an editing session's document
  (`AlterneraProxy.Editing.Document`), reusing the keys of `previous` (the
  tree the editor showed) for every node, branch, catch and condition it
  still has, by document id: a step's plugin editor keeps its component,
  a collapsed node stays collapsed, a condition row keeps its inputs.
  """
  @spec from_document(map(), sections() | nil, function()) :: sections()
  def from_document(doc, previous, skipped \\ fn _plugin, _settings, _section -> [] end) do
    fresh = from_pipeline(doc, skipped)
    known = known_keys(previous || %{})
    Map.new(fresh, fn {name, nodes} -> {name, Enum.map(nodes, &rekey(&1, known))} end)
  end

  defp known_keys(sections) do
    sections
    |> Map.values()
    |> List.flatten()
    |> Enum.reduce(%{}, &collect_keys/2)
  end

  defp collect_keys(node, acc) do
    acc =
      case Map.get(node, :doc_id) do
        nil ->
          acc

        id ->
          Map.put(
            acc,
            {:node, id},
            Map.take(node, [:key, :collapsed, :otherwise_collapsed, :generated])
          )
      end

    acc = collect_cache_condition_keys(node, acc)

    acc = collect_container_lists(node, acc)

    node
    |> parts()
    |> Enum.reduce(acc, fn {kind, part}, acc ->
      acc =
        case Map.get(part, :eid) do
          nil -> acc
          eid -> Map.put(acc, {kind, eid}, Map.take(part, [:key, :collapsed]))
        end

      acc = collect_condition_keys(Map.get(part, :conditions, %{}), acc)
      Enum.reduce(part_nodes(kind, part), acc, &collect_keys/2)
    end)
  end

  # A cache's conditions carry no editing id: their keys are kept by
  # position, per list.
  defp collect_cache_condition_keys(%{kind: :cache, doc_id: id} = node, acc)
       when is_binary(id) do
    Enum.reduce(@cache_condition_lists, acc, fn list, acc ->
      Map.put(acc, {:cache_conditions, id, list}, ordered_keys(Map.fetch!(node, list)))
    end)
  end

  defp collect_cache_condition_keys(_node, acc), do: acc

  defp ordered_keys(conditions), do: conditions |> Map.keys() |> Enum.sort_by(&key_order/1)

  defp collect_condition_keys(conditions, acc) do
    Enum.reduce(conditions, acc, fn {key, condition}, acc ->
      case is_map(condition) && Map.get(condition, "_eid") do
        eid when is_binary(eid) -> Map.put(acc, {:condition, eid}, key)
        _ -> acc
      end
    end)
  end

  defp rekey(node, known) do
    node =
      case Map.get(known, {:node, node.doc_id}) do
        nil -> node
        kept -> Map.merge(node, kept)
      end

    case node.kind do
      :step ->
        rekey_inline(node, known)

      :choice ->
        %{
          node
          | branches: Enum.map(node.branches, &rekey_part(&1, :branch, known)),
            otherwise: node.otherwise && Enum.map(node.otherwise, &rekey(&1, known))
        }

      :try ->
        %{
          node
          | steps: Enum.map(node.steps, &rekey(&1, known)),
            catches: Enum.map(node.catches, &rekey_part(&1, :catch, known))
        }

      :cache ->
        node = %{node | steps: Enum.map(node.steps, &rekey(&1, known))}

        Enum.reduce(@cache_condition_lists, node, fn list, node ->
          kept = Map.get(known, {:cache_conditions, node.doc_id, list}, [])
          Map.put(node, list, rekey_by_position(Map.fetch!(node, list), kept))
        end)

      guard when guard in [:throttle, :circuit_breaker] ->
        %{node | steps: Enum.map(node.steps, &rekey(&1, known))}
    end
  end

  # An inline For each's steps; a step without them stays as it is.
  defp rekey_inline(%{steps: steps} = node, known),
    do: %{node | steps: Enum.map(steps, &rekey(&1, known))}

  defp rekey_inline(node, _known), do: node

  defp rekey_by_position(conditions, kept) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> key_order(key) end)
    |> Enum.with_index()
    |> Map.new(fn {{key, condition}, index} -> {Enum.at(kept, index) || key, condition} end)
  end

  defp rekey_part(part, kind, known) do
    part =
      case Map.get(known, {kind, part.eid}) do
        nil -> part
        kept -> Map.merge(part, kept)
      end

    %{
      part
      | conditions: rekey_conditions(part.conditions, known),
        steps: Enum.map(part.steps, &rekey(&1, known))
    }
  end

  @doc """
  A condition map rebuilt with the keys `known` gives their `"_eid"`
  (`from_document/3`); `known` may also be a condition map the editor
  showed.
  """
  @spec rekey_conditions(map(), map()) :: map()
  def rekey_conditions(conditions, known) do
    known =
      if Enum.any?(Map.keys(known), &is_binary/1),
        do: collect_condition_keys(known, %{}),
        else: known

    Map.new(conditions, fn {key, condition} ->
      case Map.get(known, {:condition, is_map(condition) && Map.get(condition, "_eid")}) do
        nil -> {key, condition}
        kept -> {kept, condition}
      end
    end)
  end

  defp parts(%{kind: :choice} = node), do: Enum.map(node.branches, &{:branch, &1})
  defp parts(%{kind: :try} = node), do: Enum.map(node.catches, &{:catch, &1})
  defp parts(_node), do: []

  defp part_nodes(_kind, part), do: Map.get(part, :steps, [])

  # The otherwise list and a try's body hold nodes outside any part.
  defp collect_container_lists(%{kind: :choice, otherwise: list}, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect_keys/2)

  defp collect_container_lists(%{kind: kind, steps: steps}, acc)
       when kind in [:try, :cache, :throttle, :circuit_breaker, :step],
       do: Enum.reduce(steps, acc, &collect_keys/2)

  defp collect_container_lists(_node, acc), do: acc

  @doc "The editor nodes of a stored list (`from_pipeline/2`)."
  @spec editor_nodes(term(), String.t(), function()) :: [node_map()]
  def editor_nodes(nodes, section, skipped) when is_list(nodes) do
    Enum.flat_map(nodes, fn node ->
      case editor_node(node, section, skipped) do
        nil -> []
        node -> [node]
      end
    end)
  end

  def editor_nodes(_nodes, _section, _skipped), do: []

  defp editor_node(node, section, skipped) when is_map(node) do
    case Node.type(node) do
      :step ->
        editor_step(node, section, skipped)

      :choice ->
        editor_choice(node, section, skipped)

      :try ->
        editor_try(node, section, skipped)

      :cache ->
        editor_cache(Node.with_settings_inline(node), section, skipped)

      guard when guard in [:throttle, :circuit_breaker] ->
        editor_guard(guard, Node.with_settings_inline(node), section, skipped)

      :around ->
        Logger.warning(
          "PipelinesLive.Editor dropped an around container with no holding plugin: #{inspect(node)}"
        )

        nil
    end
  end

  defp editor_node(node, _section, _skipped) do
    Logger.warning("PipelinesLive.Editor dropped a stored node it cannot read: #{inspect(node)}")
    nil
  end

  defp editor_step(step, section, skipped) do
    case Step.normalize(step) do
      {:ok, normalized} ->
        plugin = Node.step_kind(normalized)
        settings = editor_settings(normalized)

        plugin
        |> new_step(settings, text(normalized, "id"))
        |> Map.merge(%{
          doc_id: doc_id(Map.get(normalized, "id")),
          description: text(normalized, "description"),
          enabled: Step.enabled?(normalized),
          on_error: Step.policy(normalized),
          # It stores none: fail for a stored step, its plugin's own for a
          # new one (`to_document/2`). Read before `Step.normalize/1`,
          # which drops a "fail".
          on_error_unset: Map.get(step, "on_error", Map.get(step, :on_error)) == nil,
          timeout_ms: timeout_text(Map.get(normalized, "timeout_ms")),
          stored: %{settings: settings, skipped: skipped.(plugin, settings, section)}
        })
        |> with_inline_steps(normalized, section, skipped)

      :error ->
        Logger.warning(
          "PipelinesLive.Editor dropped a stored step it cannot read: #{inspect(step)}"
        )

        nil
    end
  end

  defp editor_settings(step), do: loop_mode(Node.settings(step), step)

  @doc """
  `settings` with a For each's mode marked as its step editor
  (`CallEditor`) reads it: `"inline" => true` when `node` holds steps,
  `false` when a draft keeps them parked (see the moduledoc). The stored
  form has no mark; `stored_node/3` leaves it out. Any other node's
  settings are returned as they are. The flow graph marks its step
  editor through this too.
  """
  @spec loop_mode(map(), map()) :: map()
  def loop_mode(settings, node) do
    cond do
      not Node.inline_scope_kind?(Node.step_kind(node)) ->
        settings

      Node.inline_scope?(node) ->
        Map.put(settings, "inline", true)

      is_list(Map.get(node, "parked_steps", Map.get(node, :parked_steps))) ->
        Map.put(settings, "inline", false)

      true ->
        settings
    end
  end

  defp with_inline_steps(step, %{"steps" => steps}, section, skipped) when is_list(steps),
    do: Map.put(step, :steps, editor_nodes(steps, scope_side(step, section), skipped))

  defp with_inline_steps(step, %{"parked_steps" => steps}, section, skipped)
       when is_list(steps),
       do: Map.put(step, :steps, editor_nodes(steps, scope_side(step, section), skipped))

  defp with_inline_steps(step, _normalized, _section, _skipped), do: step

  defp editor_choice(node, section, skipped) do
    branches =
      node
      |> get("branches")
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn branch ->
        %{
          key: new_key("b"),
          eid: Map.get(branch, "_eid"),
          step_id: text_value(get(branch, "id")),
          description: text_value(get(branch, "description")),
          collapsed: false,
          conditions: conditions_map(get(branch, "when")),
          steps: editor_nodes(get(branch, "steps"), section, skipped)
        }
      end)

    otherwise =
      case get(node, "otherwise") do
        list when is_list(list) -> editor_nodes(list, section, skipped)
        _ -> nil
      end

    node
    |> container_base(:choice)
    |> Map.merge(%{branches: branches, otherwise: otherwise})
  end

  defp editor_try(node, section, skipped) do
    catches =
      node
      |> get("catches")
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn handler ->
        %{
          key: new_key("c"),
          eid: Map.get(handler, "_eid"),
          errors: handler |> get("errors") |> List.wrap() |> Enum.map_join(", ", &to_string/1),
          collapsed: false,
          conditions: conditions_map(get(handler, "when")),
          steps: editor_nodes(get(handler, "steps"), section, skipped),
          then: if(get(handler, "then") == "propagate", do: "propagate", else: "continue")
        }
      end)

    node
    |> container_base(:try)
    |> Map.merge(%{steps: editor_nodes(get(node, "steps"), section, skipped), catches: catches})
  end

  # A cache's settings as the panel edits them: text as typed, numbers as
  # text, conditions as the condition editor holds them. Read with string
  # keys only: a stored node has no atom keys for these.
  defp editor_cache(node, section, skipped) do
    limits = if is_map(node["limits"]), do: node["limits"], else: %{}

    node
    |> container_base(:cache)
    |> Map.merge(%{
      steps: editor_nodes(node["steps"], section, skipped),
      cache_key: text_value(node["key"]),
      ttl: timeout_text(node["ttl"]),
      store: text_value(node["store"]),
      wait_ms: timeout_text(node["wait_ms"]),
      limits: Map.new(@cache_limits, &{&1, timeout_text(Map.get(limits, &1))}),
      skip_lookup_when: conditions_map(node["skip_lookup_when"]),
      store_when: conditions_map(node["store_when"]),
      response: editor_response(node["response"])
    })
  end

  # A throttle's or circuit breaker's settings as its panel edits them:
  # the name and numbers as text, `on` as stored (nil
  # when not set, at the default).
  defp editor_guard(kind, node, section, skipped) do
    node
    |> container_base(kind)
    |> Map.merge(%{
      steps: editor_nodes(node["steps"], section, skipped),
      guard: Map.new(Guards.setting_keys(kind), &{&1, guard_text(&1, node[&1])})
    })
  end

  defp guard_text("on", [_ | _] = on), do: Enum.map(on, &to_string/1)
  defp guard_text("on", _value), do: nil
  defp guard_text(_field, value), do: timeout_text(value)

  # A response cache's rules as the panel edits them: the statuses as
  # comma-separated text (blank at the default), each yes/no rule a
  # boolean.
  defp editor_response(rules) do
    rules = if is_map(rules), do: rules, else: %{}

    statuses =
      case rules["statuses"] do
        list when is_list(list) -> Enum.map_join(list, ", ", &to_string/1)
        _none -> ""
      end

    @cache_rules
    |> Map.new(&{&1, rules[&1] == true})
    |> Map.put("statuses", statuses)
  end

  defp container_base(node, kind) do
    %{
      kind: kind,
      key: new_key("n"),
      doc_id: doc_id(get(node, "id")),
      step_id: text_value(get(node, "id")),
      description: text_value(get(node, "description")),
      enabled: get(node, "enabled") != false,
      collapsed: false
    }
  end

  @doc "A new step of `plugin` with `settings` and `step_id` (`\"\"` for none)."
  @spec new_step(String.t(), map(), String.t()) :: node_map()
  def new_step(plugin, settings, step_id) do
    %{
      kind: :step,
      key: new_key("n"),
      plugin: plugin,
      settings: settings,
      step_id: step_id,
      description: "",
      enabled: true,
      on_error: Step.initial_policy(plugin),
      timeout_ms: "",
      collapsed: false,
      generated: nil
    }
  end

  @doc """
  A new choice (one branch, with `condition` as its condition), a new try
  (one catch) or a new cache (no steps, every setting its default).
  """
  @spec new_container(
          :choice | :try | :cache | :throttle | :circuit_breaker,
          String.t(),
          map() | nil
        ) :: node_map()
  def new_container(:choice, step_id, condition) do
    %{
      kind: :choice,
      key: new_key("n"),
      step_id: step_id,
      description: "",
      enabled: true,
      collapsed: false,
      branches: [new_branch(condition)],
      otherwise: nil
    }
  end

  def new_container(:try, step_id, _condition) do
    %{
      kind: :try,
      key: new_key("n"),
      step_id: step_id,
      description: "",
      enabled: true,
      collapsed: false,
      steps: [],
      catches: [new_catch()]
    }
  end

  def new_container(:cache, step_id, _condition) do
    %{
      kind: :cache,
      key: new_key("n"),
      step_id: step_id,
      description: "",
      enabled: true,
      collapsed: false,
      steps: [],
      cache_key: "",
      ttl: "",
      store: "",
      wait_ms: "",
      limits: Map.new(@cache_limits, &{&1, ""}),
      skip_lookup_when: %{},
      store_when: %{},
      response: editor_response(nil)
    }
  end

  def new_container(kind, step_id, _condition) when kind in [:throttle, :circuit_breaker] do
    %{
      kind: kind,
      key: new_key("n"),
      step_id: step_id,
      description: "",
      enabled: true,
      collapsed: false,
      steps: [],
      guard: Map.new(Guards.setting_keys(kind), &{&1, guard_text(&1, nil)})
    }
  end

  @doc "A new branch, with `condition` (when given) as its one condition."
  @spec new_branch(map() | nil) :: map()
  def new_branch(nil),
    do: %{
      key: new_key("b"),
      step_id: "",
      description: "",
      collapsed: false,
      conditions: %{},
      steps: []
    }

  def new_branch(condition),
    do: %{
      key: new_key("b"),
      step_id: "",
      description: "",
      collapsed: false,
      conditions: %{new_key("cond_") => condition},
      steps: []
    }

  @doc "A new catch: any error, no condition, `continue`."
  @spec new_catch() :: map()
  def new_catch,
    do: %{
      key: new_key("c"),
      errors: "",
      collapsed: false,
      conditions: %{},
      steps: [],
      then: "continue"
    }

  # A list of stored conditions as the condition editor holds them.
  defp conditions_map(conditions) when is_list(conditions) do
    conditions
    |> Enum.filter(&is_map/1)
    |> Map.new(fn condition ->
      {new_key("cond_"), Map.new(condition, fn {key, value} -> {to_string(key), value} end)}
    end)
  end

  defp conditions_map(_conditions), do: %{}

  defp doc_id(id) when is_binary(id) and id != "", do: id
  defp doc_id(_id), do: nil

  defp text(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> text_value(value)
      :error -> ""
    end
  end

  defp text_value(nil), do: ""
  defp text_value(text) when is_binary(text), do: text
  defp text_value(other), do: inspect(other)

  defp timeout_text(nil), do: ""
  defp timeout_text(ms) when is_integer(ms), do: Integer.to_string(ms)
  defp timeout_text(other), do: text_value(other)

  defp get(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, String.to_existing_atom(key)))

  defp get(_other, _key), do: nil

  # ── editor → stored ─────────────────────────────────────────────────────

  @doc """
  The sections and On error in their stored form (string keys), each node as save
  writes it. A blank step id or description is left out (the resource gives
  the node its id); `enabled` only when false; `on_error` only when
  `continue`; `timeout_ms` when typed (a whole number as an integer,
  anything else as typed, for the save to refuse by name). `strip` is
  called with a plugin id and its settings and returns the settings to
  store (the editor drops the `direction` the step's side gives).
  """
  @spec to_stored(sections(), (String.t(), map() -> map())) :: %{String.t() => [map()]}
  def to_stored(sections, strip \\ fn _plugin, settings -> settings end) do
    Map.new(section_names(), fn name ->
      {name, stored_nodes(Map.get(sections, name, []), strip)}
    end)
  end

  @doc """
  The sections as the editing session's document holds them
  (`AlterneraProxy.Editing.Document`): as `to_stored/2`, but every node
  under the id the session knows it by (`doc_id`), with the id typed in
  the editor as `"_rename"` when it differs, and every branch, catch and
  condition with its `"_eid"`. Every node, branch, catch and condition
  must have its ids (`AlterneraProxyWeb.PipelinesLive.EditorSync.assign_ids/3`).
  A step of a plugin that continues on its own (Set) that fails says
  `"on_error" => "fail"`, so the session does not take it for a new step
  without one; a step read from a node that stores none
  (`on_error_unset`, until On error is picked) still stores none.
  """
  @spec to_document(sections(), (String.t(), map() -> map())) :: %{String.t() => [map()]}
  def to_document(sections, strip) do
    Map.new(section_names(), fn name ->
      {name, Enum.map(Map.get(sections, name, []), &stored_node(&1, strip, true))}
    end)
  end

  @doc "One list of editor nodes in its stored form (`to_stored/2`)."
  @spec stored_nodes([node_map()], function()) :: [map()]
  def stored_nodes(nodes, strip), do: Enum.map(nodes, &stored_node(&1, strip, false))

  defp stored_nodes(nodes, strip, ids?), do: Enum.map(nodes, &stored_node(&1, strip, ids?))

  defp stored_node(%{kind: :step} = step, strip, ids?) do
    settings = strip.(step.plugin, Map.delete(step.settings || %{}, "inline"))

    step.plugin
    |> Node.new_step(settings)
    |> identity(step, ids?)
    |> put_policy(Map.get(step, :on_error), ids? and say_fail?(step))
    |> put_timeout(Map.get(step, :timeout_ms))
    |> put_inline_steps(step, strip, ids?)
  end

  defp stored_node(%{kind: :choice} = choice, strip, ids?) do
    stored =
      %{
        "type" => "choice",
        "branches" =>
          Enum.map(choice.branches, fn branch ->
            %{
              "when" => conditions_list(branch.conditions, ids?),
              "steps" => stored_nodes(branch.steps, strip, ids?)
            }
            |> put_typed("id", Map.get(branch, :step_id))
            |> put_typed("description", Map.get(branch, :description))
            |> put_eid(branch, ids?)
          end)
      }
      |> identity(choice, ids?)

    case choice.otherwise do
      nil -> stored
      list -> Map.put(stored, "otherwise", stored_nodes(list, strip, ids?))
    end
  end

  defp stored_node(%{kind: :try} = node, strip, ids?) do
    %{
      "type" => "try",
      "steps" => stored_nodes(node.steps, strip, ids?),
      "catches" =>
        Enum.map(node.catches, fn handler ->
          handler_map =
            %{"steps" => stored_nodes(handler.steps, strip, ids?), "then" => handler.then}
            |> put_list("errors", error_types(handler.errors))
            |> put_eid(handler, ids?)

          # The document always holds the catch's lists, as
          # `Editing.Document` builds them.
          if ids?,
            do:
              handler_map
              |> Map.put("errors", error_types(handler.errors))
              |> Map.put("when", conditions_list(handler.conditions, true)),
            else: put_list(handler_map, "when", conditions_list(handler.conditions))
        end)
    }
    |> identity(node, ids?)
  end

  # A cache's settings as `Editing.Document`'s `set_cache` keeps them, so
  # the document and the editor agree on an unchanged field: text when not
  # blank, a number as an integer when it is one (else trimmed, for the
  # save to refuse by name), conditions without editing ids, a field left
  # at its default absent.
  defp stored_node(%{kind: :cache} = node, strip, ids?) do
    %{}
    |> put_typed("key", Map.get(node, :cache_key))
    |> put_number("ttl", Map.get(node, :ttl))
    |> put_typed("store", Map.get(node, :store))
    |> put_number("wait_ms", Map.get(node, :wait_ms))
    |> put_limits(Map.get(node, :limits) || %{})
    |> put_list("skip_lookup_when", conditions_list(Map.get(node, :skip_lookup_when), false))
    |> put_list("store_when", conditions_list(Map.get(node, :store_when), false))
    |> put_response(node)
    |> around(:cache, stored_nodes(node.steps, strip, ids?))
    |> identity(node, ids?)
  end

  # A throttle's or circuit breaker's settings as `set_guard` keeps them:
  # the name trimmed, a number as an integer when it is one (else trimmed,
  # for the save to refuse by name), `on` when it
  # lists any; a field left at its default absent.
  defp stored_node(%{kind: kind} = node, strip, ids?)
       when kind in [:throttle, :circuit_breaker] do
    guard = Map.get(node, :guard) || %{}

    kind
    |> Guards.setting_keys()
    |> Enum.reduce(%{}, fn field, stored -> put_guard(stored, field, Map.get(guard, field)) end)
    |> around(kind, stored_nodes(node.steps, strip, ids?))
    |> identity(node, ids?)
  end

  # An around container: its plugin's settings nested under `"settings"`.
  defp around(settings, kind, steps),
    do: %{
      "type" => "around",
      "plugin" => Node.around_plugin(kind),
      "settings" => settings,
      "steps" => steps
    }

  # What a For each holds: what it runs, and in the document what it
  # parked too (see the moduledoc), which a save leaves out.
  defp put_inline_steps(stored, step, strip, ids?) do
    cond do
      inline_loop?(step) ->
        Map.put(stored, "steps", stored_nodes(Map.get(step, :steps, []), strip, ids?))

      ids? and Map.has_key?(step, :steps) ->
        Map.put(stored, "parked_steps", stored_nodes(step.steps, strip, ids?))

      true ->
        stored
    end
  end

  # A response cache's rules, only those away from their default; none
  # (or a cache not around the Upstream step, where they do not apply and
  # the panel hides them) leaves `response` absent. A status that is not
  # a number is kept as typed, for the save to refuse by name.
  defp put_response(stored, node) do
    rules = Map.get(node, :response) || %{}

    set =
      if pivot_cache?(node) do
        flags = for rule <- @cache_rules, rules[rule] == true, into: %{}, do: {rule, true}

        case statuses_value(rules["statuses"]) do
          [] -> flags
          statuses -> Map.put(flags, "statuses", statuses)
        end
      else
        %{}
      end

    if set == %{}, do: stored, else: Map.put(stored, "response", set)
  end

  defp statuses_value(text) when is_binary(text) do
    text
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.map(fn status ->
      case Integer.parse(status) do
        {integer, ""} -> integer
        _ -> status
      end
    end)
  end

  defp statuses_value(_text), do: []

  defp put_number(stored, key, value) do
    case number_value(value) do
      nil -> stored
      number -> Map.put(stored, key, number)
    end
  end

  defp number_value(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      trimmed ->
        case Integer.parse(trimmed) do
          {integer, ""} -> integer
          _ -> trimmed
        end
    end
  end

  defp number_value(value) when is_integer(value), do: value
  defp number_value(_value), do: nil

  defp put_limits(stored, limits) do
    set =
      for field <- @cache_limits,
          value = number_value(Map.get(limits, field)),
          not is_nil(value),
          into: %{},
          do: {field, value}

    if set == %{}, do: stored, else: Map.put(stored, "limits", set)
  end

  defp put_guard(stored, "on", [_ | _] = on), do: Map.put(stored, "on", on)

  defp put_guard(stored, "name", name) when is_binary(name) do
    case String.trim(name) do
      "" -> stored
      trimmed -> Map.put(stored, "name", trimmed)
    end
  end

  defp put_guard(stored, field, value) when field not in ["on", "name"],
    do: put_number(stored, field, value)

  defp put_guard(stored, _field, _value), do: stored

  defp put_eid(stored, part, true), do: Map.put(stored, "_eid", Map.get(part, :eid))
  defp put_eid(stored, _part, false), do: stored

  # In the document a node goes by the id the session knows it by; one
  # typed differently is a rename the session is asked for.
  defp identity(stored, node, true) do
    typed = String.trim(Map.get(node, :step_id) || "")

    stored
    |> Map.put("id", Map.get(node, :doc_id))
    |> then(
      &if(typed != "" and typed != Map.get(node, :doc_id),
        do: Map.put(&1, "_rename", typed),
        else: &1
      )
    )
    |> identity_rest(node)
  end

  defp identity(stored, node, false) do
    stored
    |> put_typed("id", Map.get(node, :step_id))
    |> identity_rest(node)
  end

  defp identity_rest(stored, node) do
    stored
    |> put_typed("description", Map.get(node, :description))
    |> then(
      &if(Map.get(node, :enabled, true) == false, do: Map.put(&1, "enabled", false), else: &1)
    )
  end

  defp put_typed(stored, key, value) do
    case String.trim(value || "") do
      "" -> stored
      _text -> Map.put(stored, key, value)
    end
  end

  # Fail is stored as no key. For the session, a step of a plugin that
  # continues on its own (Set) says fail: a new step that stores none
  # starts with its plugin's own (`Plugins.Configuration.StepDefaults`).
  defp say_fail?(step),
    do:
      not Map.get(step, :on_error_unset, false) and Step.initial_policy(step.plugin) == "continue"

  defp put_policy(stored, "continue", _say_fail?), do: Map.put(stored, "on_error", "continue")
  defp put_policy(stored, _fail, true), do: Map.put(stored, "on_error", "fail")
  defp put_policy(stored, _fail, false), do: stored

  defp put_timeout(stored, value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        stored

      trimmed ->
        case Integer.parse(trimmed) do
          {ms, ""} -> Map.put(stored, "timeout_ms", ms)
          _ -> Map.put(stored, "timeout_ms", value)
        end
    end
  end

  defp put_timeout(stored, _value), do: stored

  defp put_list(stored, _key, []), do: stored
  defp put_list(stored, key, list), do: Map.put(stored, key, list)

  @doc "A catch's Errors field as a list of error types: comma or space separated, blanks left out."
  @spec error_types(String.t() | nil) :: [String.t()]
  def error_types(text) do
    (text || "")
    |> String.split([",", " ", "\n", "\t"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  A condition map as a stored list, in the order the conditions were added
  (keys end in a number that only grows).
  """
  @spec conditions_list(map() | list() | nil) :: [map()]
  def conditions_list(conditions), do: conditions_list(conditions, false)

  @doc """
  As `conditions_list/1`; with `keep_eid?` each condition keeps the
  editing session's `"_eid"` (`to_document/2`), else it is dropped, as
  nothing but the session may see it.
  """
  @spec conditions_list(map() | list() | nil, boolean()) :: [map()]
  def conditions_list(conditions, keep_eid?) when is_map(conditions) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> key_order(key) end)
    |> Enum.map(fn {_key, condition} -> eid(condition, keep_eid?) end)
  end

  def conditions_list(conditions, keep_eid?) when is_list(conditions),
    do: Enum.map(conditions, &eid(&1, keep_eid?))

  def conditions_list(_conditions, _keep_eid?), do: []

  defp eid(condition, true), do: condition
  defp eid(condition, false) when is_map(condition), do: Map.delete(condition, "_eid")
  defp eid(condition, false), do: condition

  @doc "The order of a condition key: its prefix, then its number."
  @spec key_order(term()) :: {String.t(), integer()}
  def key_order(key) do
    case Regex.run(~r/^(.*?)(\d+)$/, to_string(key), capture: :all_but_first) do
      [prefix, number] -> {prefix, String.to_integer(number)}
      nil -> {to_string(key), 0}
    end
  end

  # ── walking ─────────────────────────────────────────────────────────────

  @doc """
  Every node of the sections and On error, depth first in `Pipelines.Node.walk/4`'s
  order (a container before its lists: a choice's branches then its
  otherwise, a try's body then its catches), as `{node, list_key, index}`.
  """
  @spec walk(sections()) :: [{node_map(), String.t(), non_neg_integer()}]
  def walk(sections) do
    Enum.flat_map(section_names(), fn name -> walk_list(Map.get(sections, name, []), name) end)
  end

  defp walk_list(nodes, list_key) do
    nodes
    |> Enum.with_index()
    |> Enum.flat_map(fn {node, index} ->
      [
        {node, list_key, index}
        | Enum.flat_map(child_lists(node), fn {key, list} -> walk_list(list, key) end)
      ]
    end)
  end

  @doc "The lists a node holds, as `{list_key, nodes}`, in walk order."
  @spec child_lists(node_map()) :: [{String.t(), [node_map()]}]
  def child_lists(%{kind: :choice} = node) do
    Enum.map(node.branches, &{&1.key, &1.steps}) ++
      if(node.otherwise, do: [{node.key <> "/otherwise", node.otherwise}], else: [])
  end

  def child_lists(%{kind: :try} = node),
    do: [{node.key <> "/try", node.steps} | Enum.map(node.catches, &{&1.key, &1.steps})]

  def child_lists(%{kind: :cache} = node), do: [{node.key <> "/cache", node.steps}]

  def child_lists(%{kind: kind} = node) when kind in [:throttle, :circuit_breaker],
    do: [{node.key <> "/" <> Atom.to_string(kind), node.steps}]

  def child_lists(node) do
    if inline_loop?(node), do: [{scope_key(node), Map.get(node, :steps, [])}], else: []
  end

  @doc """
  The list key of the steps an inline scope holds: `<key>/each` for a
  For each, `<key>/async` for an Async (`Pipelines.Node.inline_segment/1`).
  """
  @spec scope_key(node_map()) :: String.t()
  def scope_key(%{key: key} = node), do: key <> "/" <> scope_segment(node)

  @doc "The path segment of an inline scope's steps: `each` or `async`."
  @spec scope_segment(node_map()) :: String.t()
  def scope_segment(%{plugin: plugin}), do: Node.inline_segment(%{"type" => plugin})

  @doc """
  Whether a path or list key lies inside an inline For each or Async:
  it has an `/each/` or `/async/` segment.
  """
  @spec in_scope?(String.t()) :: boolean()
  def in_scope?(path), do: String.contains?(path, ["/each/", "/async/"])

  @doc "Whether an editor node is a For each or an Async that runs its own steps."
  @spec inline_loop?(node_map()) :: boolean()
  def inline_loop?(%{kind: :step, plugin: plugin, settings: %{"inline" => true}}),
    do: Node.inline_scope_kind?(plugin)

  def inline_loop?(_node), do: false

  @doc """
  The side of the steps an inline scope `node` holds, standing in a
  section on `side` (`Pipelines.Node.inline_side/2`).
  """
  @spec scope_side(node_map(), String.t()) :: String.t()
  def scope_side(%{plugin: plugin}, side), do: Node.inline_side(plugin, side)

  @doc """
  The side of a node at `path` (a stored path or a list key) in a section
  on `side`: each inline scope on the way picks the side of the steps it
  holds (`Pipelines.Node.inline_side/2`, as `Pipelines.FlowCheck` checks
  them). A For each's run on its own side, an Async's on the request.
  """
  @spec path_side(String.t(), String.t()) :: String.t()
  def path_side(path, side) do
    path
    |> String.split("/")
    |> Enum.reduce(side, fn
      "each", side -> Node.inline_side("for_each", side)
      "async", side -> Node.inline_side("async", side)
      _segment, side -> side
    end)
  end

  @doc "Every list key of `sections`."
  @spec list_keys(sections()) :: [String.t()]
  def list_keys(sections) do
    section_names() ++
      Enum.flat_map(walk(sections), fn {node, _list, _index} ->
        Enum.map(child_lists(node), &elem(&1, 0))
      end)
  end

  @doc "The list keys inside `node`, at any depth."
  @spec inner_list_keys(node_map()) :: [String.t()]
  def inner_list_keys(node) do
    Enum.flat_map(child_lists(node), fn {key, list} ->
      [key | Enum.flat_map(list, &inner_list_keys/1)]
    end)
  end

  @doc "`{:ok, node, list_key, index}` for the node with `key`, or `:error`."
  @spec find(sections(), String.t()) :: {:ok, node_map(), String.t(), non_neg_integer()} | :error
  def find(sections, key) do
    case Enum.find(walk(sections), fn {node, _list, _index} -> node.key == key end) do
      {node, list, index} -> {:ok, node, list, index}
      nil -> :error
    end
  end

  @doc "The top-level list (a section or `on_error`) a list key lies in, or nil."
  @spec section_of_list(sections(), String.t()) :: String.t() | nil
  def section_of_list(sections, list_key) do
    if list_key in section_names() do
      list_key
    else
      Enum.find(section_names(), fn name ->
        list_key in list_keys(%{name => Map.get(sections, name, [])})
      end)
    end
  end

  @doc "The top-level list (a section or `on_error`) the node with `key` lies in, or nil."
  @spec section_of(sections(), String.t()) :: String.t() | nil
  def section_of(sections, key) do
    case find(sections, key) do
      {:ok, _node, list, _index} -> section_of_list(sections, list)
      :error -> nil
    end
  end

  @doc """
  Every plugin step of the top-level list `section` that the walk visits before
  the node `key`, in walk order: the steps whose output the node gets
  (a container's branching is not followed; every earlier step counts).
  """
  @spec steps_before(sections(), String.t(), String.t()) :: [node_map()]
  def steps_before(sections, section, key) do
    # A step inside a loop runs after what stands before the outermost one.
    stop =
      case loops_around(sections, key) do
        [loop | _inner] -> loop.key
        [] -> key
      end

    %{section => Map.get(sections, section, [])}
    |> walk()
    |> outside_loops()
    |> Enum.take_while(fn {node, _list, _index} -> node.key != stop end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(&(&1.kind == :step))
  end

  @doc """
  Every plugin step whose outputs the node `key` may read
  (`Plugin.StepOutputs`), in flow order: the steps the walk visits
  before it across Before, Implementation and After (a step inside an
  earlier Choice branch or Try counts; the node's own steps, after it in
  the walk, do not). An On error node reads every step of those three
  and the On error steps before it. `Pipelines.FlowCheck` refuses any
  other at save. `[]` for a key not in `sections`.

  The steps inside an inline For each are a pipeline of their own: one of
  them reads the steps before it there, and nothing outside reads them.
  """
  @spec steps_before(sections(), String.t()) :: [node_map()]
  def steps_before(sections, key) do
    case sections |> loops_around(key) |> List.last() do
      nil -> steps_before_outside(sections, key)
      loop -> loop |> loop_walk() |> outside_loops() |> nodes_until(key) |> only_steps()
    end
  end

  defp steps_before_outside(sections, key) do
    flow = sections |> Map.take(~w(before implementation after)) |> walk() |> outside_loops()

    on_error =
      %{"on_error" => Map.get(sections, "on_error", [])} |> walk() |> outside_loops()

    cond do
      Enum.any?(flow, &(elem(&1, 0).key == key)) ->
        flow |> nodes_until(key) |> only_steps()

      Enum.any?(on_error, &(elem(&1, 0).key == key)) ->
        only_steps(Enum.map(flow, &elem(&1, 0))) ++ (on_error |> nodes_until(key) |> only_steps())

      true ->
        []
    end
  end

  @doc """
  The keys of the nodes that run while an error is handled, where
  `${error.<field>}` is set: every node of On error and of a Try's
  catches, at any depth, a Try's own steps inside one too. The steps of an
  inline For each are a pipeline of their own and run without it.
  """
  @spec error_handling_keys(sections()) :: MapSet.t(String.t())
  def error_handling_keys(sections) do
    Enum.reduce(section_names(), MapSet.new(), fn name, acc ->
      handling_keys(Map.get(sections, name, []), name == "on_error", acc)
    end)
  end

  defp handling_keys(nodes, handling?, acc) do
    Enum.reduce(nodes, acc, fn node, acc ->
      acc = if handling?, do: MapSet.put(acc, node.key), else: acc

      Enum.reduce(child_lists(node), acc, fn {list_key, list}, acc ->
        handling_keys(list, inner_handling?(node, list_key, handling?), acc)
      end)
    end)
  end

  defp inner_handling?(%{kind: :try} = node, list_key, handling?),
    do: handling? or list_key != node.key <> "/try"

  defp inner_handling?(node, _list_key, handling?), do: handling? and not inline_loop?(node)

  defp nodes_until(walked, key) do
    walked
    |> Enum.take_while(fn {node, _list, _index} -> node.key != key end)
    |> Enum.map(&elem(&1, 0))
  end

  defp only_steps(nodes), do: Enum.filter(nodes, &(&1.kind == :step))

  defp loop_walk(loop), do: walk_list(Map.get(loop, :steps, []), scope_key(loop))

  # The inline loops `key` lies in, outermost first.
  defp loops_around(sections, key) do
    for {node, _list, _index} <- walk(sections),
        inline_loop?(node),
        Enum.any?(loop_walk(node), fn {inner, _list, _index} -> inner.key == key end),
        do: node
  end

  # A walk without what its inline loops hold.
  defp outside_loops(walked) do
    inside =
      for {node, _list, _index} <- walked,
          inline_loop?(node),
          {inner, _list, _index} <- loop_walk(node),
          into: MapSet.new(),
          do: inner.key

    Enum.reject(walked, fn {node, _list, _index} -> MapSet.member?(inside, node.key) end)
  end

  # ── changing ────────────────────────────────────────────────────────────

  @doc """
  Rebuilds every list: `fun.(list_key, nodes)` returns the list to keep,
  then the nodes it holds are rebuilt the same way.
  """
  @spec map_lists(sections(), (String.t(), [node_map()] -> [node_map()])) :: sections()
  def map_lists(sections, fun) do
    Map.new(sections, fn {name, list} -> {name, map_list(name, list, fun)} end)
  end

  defp map_list(list_key, list, fun),
    do: list_key |> fun.(list) |> Enum.map(&map_node_lists(&1, fun))

  defp map_node_lists(%{kind: :choice} = node, fun) do
    %{
      node
      | branches: Enum.map(node.branches, &%{&1 | steps: map_list(&1.key, &1.steps, fun)}),
        otherwise: node.otherwise && map_list(node.key <> "/otherwise", node.otherwise, fun)
    }
  end

  defp map_node_lists(%{kind: :try} = node, fun) do
    %{
      node
      | steps: map_list(node.key <> "/try", node.steps, fun),
        catches: Enum.map(node.catches, &%{&1 | steps: map_list(&1.key, &1.steps, fun)})
    }
  end

  defp map_node_lists(%{kind: :cache} = node, fun),
    do: %{node | steps: map_list(node.key <> "/cache", node.steps, fun)}

  defp map_node_lists(%{kind: kind} = node, fun) when kind in [:throttle, :circuit_breaker],
    do: %{node | steps: map_list(node.key <> "/" <> Atom.to_string(kind), node.steps, fun)}

  defp map_node_lists(node, fun) do
    if inline_loop?(node),
      do: Map.put(node, :steps, map_list(scope_key(node), Map.get(node, :steps, []), fun)),
      else: node
  end

  @doc "`fun` applied to the node with `key`."
  @spec update_node(sections(), String.t(), (node_map() -> node_map())) :: sections()
  def update_node(sections, key, fun) do
    map_lists(sections, fn _list, nodes ->
      Enum.map(nodes, fn
        %{key: ^key} = node -> fun.(node)
        node -> node
      end)
    end)
  end

  @doc "`fun` applied to the branch or catch with `key`."
  @spec update_part(sections(), String.t(), (map() -> map())) :: sections()
  def update_part(sections, key, fun) do
    map_lists(sections, fn _list, nodes ->
      Enum.map(nodes, fn
        %{kind: :choice} = node ->
          %{node | branches: Enum.map(node.branches, &if(&1.key == key, do: fun.(&1), else: &1))}

        %{kind: :try} = node ->
          %{node | catches: Enum.map(node.catches, &if(&1.key == key, do: fun.(&1), else: &1))}

        %{kind: :cache} = node ->
          update_cache_conditions(node, key, fun)

        node ->
          node
      end)
    end)
  end

  # A cache's condition list is a part only to the condition editor: `fun`
  # gets `%{key, conditions}` and its conditions are kept.
  defp update_cache_conditions(node, key, fun) do
    Enum.reduce(@cache_condition_lists, node, fn list, node ->
      if cache_condition_owner(node, list) == key do
        %{conditions: conditions} = fun.(%{key: key, conditions: Map.fetch!(node, list)})
        Map.put(node, list, conditions)
      else
        node
      end
    end)
  end

  @doc """
  The owner key of a cache's condition list (`:skip_lookup_when`,
  `:store_when`): what the condition editor's picker names, as it names
  a branch or catch.
  """
  @spec cache_condition_owner(node_map(), atom()) :: String.t()
  def cache_condition_owner(node, list) when list in @cache_condition_lists,
    do: "#{node.key}/#{list}"

  @doc """
  The condition holders of a node, each `%{key, conditions}` or a branch
  or catch: a choice's branches, a try's catches, a cache's two lists.
  """
  @spec condition_parts(node_map()) :: [map()]
  def condition_parts(%{kind: :choice} = node), do: node.branches
  def condition_parts(%{kind: :try} = node), do: node.catches

  def condition_parts(%{kind: :cache} = node),
    do:
      Enum.map(
        @cache_condition_lists,
        &%{key: cache_condition_owner(node, &1), conditions: Map.fetch!(node, &1)}
      )

  def condition_parts(_step), do: []

  @doc "Whether a branch or catch with `key` exists."
  @spec part?(sections(), String.t()) :: boolean()
  def part?(sections, key) do
    Enum.any?(walk(sections), fn {node, _list, _index} ->
      Enum.any?(condition_parts(node), &(&1.key == key))
    end)
  end

  @doc "The sections without the node with `key`."
  @spec remove(sections(), String.t()) :: sections()
  def remove(sections, key),
    do: map_lists(sections, fn _list, nodes -> Enum.reject(nodes, &(&1.key == key)) end)

  @doc "`node` inserted into the list `list_key` at `index` (clamped)."
  @spec insert(sections(), String.t(), integer(), node_map()) :: sections()
  def insert(sections, list_key, index, node) do
    map_lists(sections, fn
      ^list_key, nodes -> List.insert_at(nodes, max(0, min(index, length(nodes))), node)
      _list, nodes -> nodes
    end)
  end

  @doc """
  Moves the node `key` to `index` of the list `list_key`: `{:ok,
  sections}`, or `{:error, reason}` when there is no such node or list,
  the list lies inside the node itself, the node is the pivot (or the Try
  or cache around it) and the list is another, or the list holds the
  pivot alone (`pivot_lists/1`).
  """
  @spec move(sections(), String.t(), String.t(), integer()) ::
          {:ok, sections()} | {:error, String.t()}
  def move(sections, key, list_key, index) do
    with {:ok, node, from, _at} <- find(sections, key),
         :ok <- movable(sections, node, from, list_key) do
      {:ok, sections |> remove(key) |> insert(list_key, index, node)}
    else
      :error -> {:error, "no node #{inspect(key)}"}
      {:error, reason} -> {:error, reason}
    end
  end

  # Why `node`, now in `from`, may not go to `list_key`; `:ok` when it may.
  defp movable(sections, node, from, list_key) do
    cond do
      list_key not in list_keys(sections) ->
        {:error, "no list #{inspect(list_key)}"}

      list_key in inner_list_keys(node) ->
        {:error, "a node cannot move into itself"}

      pivot_node?(node) and list_key != from ->
        {:error, "the Continue or Upstream step stays in Implementation"}

      from != list_key and pivot_list?(sections, list_key) ->
        {:error, "the list holds the Continue or Upstream step alone"}

      true ->
        :ok
    end
  end

  @doc ~s[Moves the node `key` one place up (`"up"`) or down (`"down"`) within its list.]
  @spec shift(sections(), String.t(), String.t()) :: {:ok, sections()} | :error
  def shift(sections, key, direction) when direction in ["up", "down"] do
    with {:ok, node, list, at} <- find(sections, key) do
      to = if direction == "up", do: at - 1, else: at + 1
      length = length(list_nodes(sections, list))

      if to >= 0 and to < length do
        {:ok, sections |> remove(key) |> insert(list, to, node)}
      else
        :error
      end
    end
  end

  def shift(_sections, _key, _direction), do: :error

  @doc "The nodes of the list `list_key` (`[]` when there is none)."
  @spec list_nodes(sections(), String.t()) :: [node_map()]
  def list_nodes(sections, list_key) do
    case Map.fetch(sections, list_key) do
      {:ok, list} ->
        list

      :error ->
        Enum.find_value(walk(sections), [], fn {node, _list, _index} ->
          Enum.find_value(child_lists(node), fn
            {^list_key, list} -> list
            _ -> nil
          end)
        end)
    end
  end

  # ── sides ───────────────────────────────────────────────────────────────

  @doc """
  The index of the pivot in Implementation: an enabled Continue or
  Upstream step, a cache whose only step is an Upstream (the response
  cache), or a Try whose only step is either, as its first node
  (`Pipelines.Flow.split/1`'s rule, on the editor's nodes); nil without
  one.
  """
  @spec pivot_index(sections()) :: non_neg_integer() | nil
  def pivot_index(sections) do
    case Map.get(sections, "implementation", []) do
      [node | _rest] -> if pivot_node?(node), do: 0, else: nil
      _empty -> nil
    end
  end

  @doc "The key of the pivot step itself (inside its Try or cache when it has one), or nil."
  @spec pivot_key(sections()) :: String.t() | nil
  def pivot_key(sections) do
    case pivot_index(sections) && hd(Map.fetch!(sections, "implementation")) do
      nil -> nil
      node -> innermost_pivot(node).key
    end
  end

  defp innermost_pivot(%{kind: kind, steps: [inner]}) when kind in [:try, :cache],
    do: innermost_pivot(inner)

  defp innermost_pivot(step), do: step

  @doc "The Try around the pivot, or nil (no pivot, or one standing alone)."
  @spec pivot_try(sections()) :: node_map() | nil
  def pivot_try(sections) do
    case pivot_index(sections) && hd(Map.fetch!(sections, "implementation")) do
      %{kind: :try} = node -> node
      _none -> nil
    end
  end

  @doc "The cache around the pivot (the response cache, alone or inside its Try), or nil."
  @spec pivot_cache(sections()) :: node_map() | nil
  def pivot_cache(sections) do
    case pivot_index(sections) && hd(Map.fetch!(sections, "implementation")) do
      %{kind: :cache} = node -> node
      %{kind: :try, steps: [%{kind: :cache} = node]} -> node
      _none -> nil
    end
  end

  @doc ~s|The kind of the pivot (`"continue"`, `"upstream"`), or nil.|
  @spec pivot_kind(sections()) :: String.t() | nil
  def pivot_kind(sections) do
    case pivot_key(sections) do
      nil -> nil
      key -> with {:ok, %{plugin: plugin}, _list, _index} <- find(sections, key), do: plugin
    end
  end

  @doc "Whether an editor node is enabled: a node without the key is."
  @spec enabled?(node_map()) :: boolean()
  def enabled?(node), do: Map.get(node, :enabled, true) != false

  @doc "Whether an editor node is an enabled pivot step."
  @spec pivot?(node_map()) :: boolean()
  def pivot?(%{kind: :step, plugin: plugin} = node) when plugin in @pivot_plugins,
    do: Map.get(node, :enabled, true) != false

  def pivot?(_node), do: false

  @doc """
  Whether an editor node is a cache whose only step is an Upstream: the
  response cache (`Pipelines.Flow.pivot_cache?/1`). A disabled cache
  still holds the pivot (its Upstream runs uncached); Continue never
  stands in a cache.
  """
  @spec pivot_cache?(node_map()) :: boolean()
  def pivot_cache?(%{kind: :cache, steps: [%{kind: :step, plugin: "upstream"}]}), do: true
  def pivot_cache?(_node), do: false

  @doc """
  The pivot Upstream wrapped in a new cache (`new_container/3`'s, its
  steps the Upstream as it was: key, id, settings, enabled state), in its
  place in Implementation or in the Try around it: the response cache.
  `{:ok, sections, cache}`, or `:error` when the pivot is not an Upstream
  or is already inside a cache.
  """
  @spec cache_pivot_upstream(sections()) :: {:ok, sections(), node_map()} | :error
  def cache_pivot_upstream(sections) do
    with key when is_binary(key) <- pivot_key(sections),
         nil <- pivot_cache(sections),
         {:ok, %{kind: :step, plugin: "upstream"} = upstream, list, index} <- find(sections, key) do
      cache = %{new_container(:cache, "", nil) | steps: [upstream]}
      {:ok, sections |> remove(key) |> insert(list, index, cache), cache}
    else
      _not_a_bare_upstream -> :error
    end
  end

  @doc """
  The response cache `cache_key` replaced by the Upstream it holds:
  `{:ok, sections, upstream}`, or `:error` when `cache_key` is not the
  cache around the pivot.
  """
  @spec uncache_pivot_upstream(sections(), String.t()) ::
          {:ok, sections(), node_map()} | :error
  def uncache_pivot_upstream(sections, cache_key) do
    with %{key: ^cache_key, steps: [upstream]} <- pivot_cache(sections),
         {:ok, _cache, list, index} <- find(sections, cache_key) do
      {:ok, sections |> remove(cache_key) |> insert(list, index, upstream), upstream}
    else
      _not_the_response_cache -> :error
    end
  end

  defp pivot_try?(%{kind: :try, steps: [step]} = node),
    do: Map.get(node, :enabled, true) != false and (pivot?(step) or pivot_cache?(step))

  defp pivot_try?(_node), do: false

  # The pivot, a response cache around it, or a Try around either.
  defp pivot_node?(node), do: pivot?(node) or pivot_cache?(node) or pivot_try?(node)

  @doc """
  The list keys that hold the pivot alone: Implementation with a pivot,
  the body of the Try around it and the body of the cache around it. No
  picker adds there and no drop lands there.
  """
  @spec pivot_lists(sections()) :: [String.t()]
  def pivot_lists(sections) do
    case pivot_index(sections) do
      nil ->
        []

      _index ->
        try_list = with %{key: key} <- pivot_try(sections), do: key <> "/try"
        cache_list = with %{key: key} <- pivot_cache(sections), do: key <> "/cache"
        Enum.reject(["implementation", try_list, cache_list], &is_nil/1)
    end
  end

  @doc """
  The lists that hold the pivot alone, where no picker adds: an
  Implementation with a pivot and the body of the Try or cache around it.
  """
  @spec pivot_list?(sections(), String.t()) :: boolean()
  def pivot_list?(sections, list_key), do: list_key in pivot_lists(sections)

  @doc """
  The list keys where a step that opens the rest of the exchange may
  stand (`Pipelines.FlowCheck.opener_plugins/0`): Before and every list
  inside a container there, but not inside a For each (the rest of the
  exchange runs once) or a cache (a hit would skip it).
  """
  @spec opener_lists(sections()) :: [String.t()]
  def opener_lists(sections), do: ["before" | opener_inner_lists(Map.get(sections, "before", []))]

  defp opener_inner_lists(nodes) do
    Enum.flat_map(nodes, fn node ->
      if node.kind == :cache or inline_loop?(node),
        do: [],
        else:
          Enum.flat_map(child_lists(node), fn {key, list} -> [key | opener_inner_lists(list)] end)
    end)
  end

  @doc """
  Whether a plugin (module) is a pivot, Continue or Upstream.
  """
  @spec pivot_plugin?(module()) :: boolean()
  def pivot_plugin?(plugin), do: :pivot in plugin.sides()

  @doc """
  Whether a pivot plugin (by id) may stand at a pivot place: Upstream
  not on an answer-only site, Continue not in a cache.
  """
  @spec pivot_fits?(String.t(), atom(), String.t() | nil) :: boolean()
  def pivot_fits?("upstream", site, _list_key), do: site != :answer_only
  def pivot_fits?(_continue, _site, list_key), do: not cache_place?(list_key)

  @doc """
  The lists where a pivot may be added: an empty Implementation, and the
  empty steps of a Try that is Implementation's only node. A pivot
  cannot stand beside other nodes (`Pipelines.FlowCheck`).
  """
  @spec pivot_place?(sections(), String.t() | nil) :: boolean()
  def pivot_place?(sections, list_key), do: pivot_place(sections) == list_key

  @doc """
  The list whose picker offers Continue and Upstream (`pivot_place?/2`),
  or nil: an empty Implementation, the empty steps of a Try that is its
  only node, and the empty steps of a cache that is its only node or
  that Try's only step (there Upstream only: `cache_place?/1`).
  """
  @spec pivot_place(sections()) :: String.t() | nil
  def pivot_place(sections) do
    case Map.get(sections, "implementation", []) do
      [] -> "implementation"
      [%{kind: :try, steps: [], key: key}] -> key <> "/try"
      [%{kind: :cache, steps: [], key: key}] -> key <> "/cache"
      [%{kind: :try, steps: [%{kind: :cache, steps: [], key: key}]}] -> key <> "/cache"
      _other -> nil
    end
  end

  @doc """
  Whether a pivot place is a cache's steps, where Continue is not
  offered: a cache wraps an Upstream, never a Continue (`FlowCheck`).
  """
  @spec cache_place?(String.t() | nil) :: boolean()
  def cache_place?(list_key), do: is_binary(list_key) and String.ends_with?(list_key, "/cache")

  @doc """
  The side of a top-level list (see "Sides"): Before `"request"`,
  Implementation `"answer"`, or `"response"` while it holds the pivot,
  After `"response"`, On error `"on_error"`.
  """
  @spec section_side(sections(), String.t()) :: String.t()
  def section_side(_sections, "before"), do: "request"

  def section_side(sections, "implementation"),
    do: if(pivot_index(sections), do: "response", else: "answer")

  def section_side(_sections, "after"), do: "response"
  def section_side(_sections, "on_error"), do: "on_error"

  @doc "The side of the node with `key` (see \"Sides\"), or nil when there is no such node."
  @spec side_of(sections(), String.t()) :: String.t() | nil
  def side_of(sections, key) do
    case find(sections, key) do
      {:ok, _node, list, _index} -> side_of_list(sections, list)
      :error -> nil
    end
  end

  @doc "The side of the list `list_key` (see \"Sides\"), nil for a list there is not."
  @spec side_of_list(sections(), String.t()) :: String.t() | nil
  def side_of_list(sections, list_key) do
    case section_of_list(sections, list_key) do
      nil ->
        nil

      section ->
        path_side(list_key, section_side(sections, section))
    end
  end

  # ── ids and paths ───────────────────────────────────────────────────────

  @doc """
  Every node's step id (the typed one, else the one save gives it,
  `Step.assign_flow_ids/2` against the pipeline's `previous` lists)
  and path: `%{key => %{id: id | nil, path: path}}`. `stored` is
  `to_stored/2`'s answer for the same sections.
  """
  @spec info(sections(), map(), map()) :: %{
          String.t() => %{id: String.t() | nil, path: String.t()}
        }
  def info(sections, stored, previous) do
    assigned = Step.assign_flow_ids(stored, previous || %{})

    pairs =
      Enum.flat_map(section_names(), fn name ->
        Node.flatten(Map.get(assigned, name, []), name)
      end)

    sections
    |> walk()
    |> Enum.zip(pairs)
    |> Map.new(fn {{node, _list, _index}, {stored_node, path}} ->
      {node.key, %{id: Node.id(stored_node), path: path}}
    end)
  end

  @doc """
  The stored sections with every node given the id `info/3` shows: what
  save writes, so a node stored before nodes had ids gets one at the next
  save even when nothing else changed.
  """
  @spec with_ids(map(), map()) :: map()
  def with_ids(stored, previous), do: Step.assign_flow_ids(stored, previous || %{})

  @doc "A path as a DOM id fragment: `after/2/branch:0/1` → `after-2-branch-0-1`."
  @spec dom(String.t()) :: String.t()
  def dom(path), do: String.replace(path, ~r/[^A-Za-z0-9_]+/, "-")

  @doc "The path of a list: a section's name, or its container's path and segment."
  @spec list_path(String.t(), String.t() | nil) :: String.t()
  def list_path(parent, nil), do: parent
  def list_path(parent, segment), do: "#{parent}/#{segment}"

  @doc """
  `sections` with every place that names `old` of `kind` pointing at `new`
  (`Pipelines.Refs.rename/5`, `opts` its options), each step's `stored`
  kept as it was: a rename changes the draft, not what was saved.
  """
  @spec rename(map(), Refs.Ref.kind(), String.t(), String.t(), keyword()) :: map()
  def rename(sections, kind, old, new, opts \\ []) do
    case Refs.rename(sections, kind, old, new, opts) do
      {:ok, renamed, _done} -> keep_stored(renamed, sections)
      {:partial, renamed, _done, _left} -> keep_stored(renamed, sections)
    end
  end

  @doc "`renamed` with each step's `stored` as `sections` has it."
  @spec keep_stored(map(), map()) :: map()
  def keep_stored(renamed, sections) do
    sections
    |> walk()
    |> Enum.reduce(renamed, fn
      {%{key: key, stored: stored}, _list, _index}, acc ->
        update_node(acc, key, &Map.put(&1, :stored, stored))

      _other, acc ->
        acc
    end)
  end
end
