defmodule AlterneraProxy.Pipelines.Raises do
  @moduledoc """
  The errors that can reach a pipeline's On error: what each step of
  Before, Implementation and After can fail with (its plugin's optional
  `raises/1`, `AlterneraProxy.Plugin`), less what a try around it catches,
  for the editor's On error list and a Choice that switches over them.

    * A step's types are its plugin's `raises/1` for its settings, plus
      `unresolved_variable` when a text its `templates/1` lists references
      a tenant variable. A plugin without `raises/1` raises types of its
      own, unnamed (`others`), as does a step that names some only its run
      knows (a script's computed `fail(...)` type, a called pipeline's).
    * A Throttle container raises `throttled` and a Circuit breaker
      container `circuit_open`, for the calls of the steps inside.
    * A step whose `on_error` is `continue` (`Step.policy/1`) raises
      nothing: it records the failure and goes on.
    * A try catches a type when one of its catches lists it (or lists
      none) with no `when` conditions and does not propagate; a catch with
      conditions may let it through, so the type stays in the list. What a
      catch's own steps raise goes on outward.
    * Disabled nodes, and what a disabled container holds, raise nothing.

  `any_step/1` names the runner's types any step can fail with, which no
  plugin lists: `crashed`, `timeout`, and `deadline` when the pipeline has
  a `deadline_ms`. The body steps' limits (`body_too_large`,
  `body_unavailable`, `memory_limit`) depend on the exchange, not the
  settings, and are not listed.

  The status is what the client gets when nothing answers the error
  (`Pipelines.ErrorAnswer.status/1`), as text: a Fail step's own status, an
  upstream 4xx for `http_status`, the status a plugin declares for the
  type (`{type, status}` in its `raises/1`, a refusal's `refuses:`) or
  a Throttle or Circuit breaker container's refusal declares, else the
  type's own (`ErrorAnswer.default_status/1`: 500 for the pipeline's own
  failures, 503, 504, or 502 for the upstream's).
  """

  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.StepKinds

  @type source :: %{id: String.t() | nil, path: String.t(), plugin: String.t() | nil}
  @type entry :: %{type: String.t(), status: String.t(), from: [source()]}

  @sections ~w(before implementation after)
  @proxy_types Enum.map(Error.types(), & &1.type)

  @doc """
  The error types that can reach On error, in the order the walk meets
  them, each with the client's status and the steps that raise it; and
  the steps that raise types they do not name (`others`).
  """
  @spec of(map()) :: %{types: [entry()], others: [source()]}
  def of(pipeline) when is_map(pipeline) do
    raised =
      Enum.flat_map(@sections, fn section ->
        walk(Flow.get(pipeline, String.to_existing_atom(section)), section, nil, [])
      end)

    {others, typed} = Enum.split_with(raised, &(&1.type == :others))

    order = typed |> Enum.map(& &1.type) |> Enum.uniq()
    grouped = Enum.group_by(typed, & &1.type)

    types =
      order
      |> Enum.map(&{&1, Map.fetch!(grouped, &1)})
      |> Enum.map(fn {type, raised} ->
        %{
          type: type,
          status: raised |> Enum.map(& &1.status) |> Enum.uniq() |> Enum.join(" or "),
          from: raised |> Enum.map(& &1.source) |> Enum.uniq()
        }
      end)

    %{types: types, others: others |> Enum.map(& &1.source) |> Enum.uniq()}
  end

  @doc "The runner's types any step can fail with, for the summary line."
  @spec any_step(map()) :: [String.t()]
  def any_step(pipeline) when is_map(pipeline) do
    deadline = Map.get(pipeline, "deadline_ms", Map.get(pipeline, :deadline_ms))
    ["crashed", "timeout"] ++ if(is_integer(deadline), do: ["deadline"], else: [])
  end

  @doc """
  The types On error tells apart: those a condition of a choice branch
  there names (`error` condition on its type, `equals` or a list).
  """
  @spec handled(map()) :: [String.t()]
  def handled(pipeline) when is_map(pipeline) do
    pipeline
    |> Flow.get(:on_error)
    |> Node.flatten(:on_error, skip_disabled: true)
    |> Enum.flat_map(fn {node, _path} ->
      if Node.type(node) == :choice,
        do: node |> get("branches") |> List.wrap() |> Enum.flat_map(&branch_types/1),
        else: []
    end)
    |> Enum.uniq()
  end

  defp branch_types(branch) when is_map(branch) do
    branch
    |> get("when")
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"type" => "error"} = condition ->
        if Map.get(condition, "name", "type") == "type",
          do: condition |> Map.get("value") |> List.wrap() |> Enum.filter(&is_binary/1),
          else: []

      _other ->
        []
    end)
  end

  defp branch_types(_branch), do: []

  # ── the walk ───────────────────────────────────────────────────────────

  # `catching`: the types the tries around the node catch, `:all` for one
  # that catches every type, nil for none.
  defp walk(nodes, parent, segment, catching) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.flat_map(fn {node, index} ->
      path = Node.child_path(parent, segment, index)

      if is_map(node) and not Node.disabled?(node),
        do: node_raises(node, path, catching),
        else: []
    end)
  end

  defp walk(_nodes, _parent, _segment, _catching), do: []

  defp node_raises(node, path, catching) do
    case Node.type(node) do
      :step ->
        own =
          node
          |> step_types(path)
          |> Enum.reject(fn {type, _declared} -> caught?(type, catching) end)
          |> Enum.map(fn {type, declared} -> raised(type, declared, node, path) end)

        own ++ children(node, path, catching)

      :try ->
        body_catching = merge(catching, try_catches(node))

        node
        |> Node.children()
        |> Enum.flat_map(fn
          {"try", list} -> walk(list, path, "try", body_catching)
          {segment, list} -> walk(list, path, segment, catching)
        end)

      guard when guard in [:throttle, :circuit_breaker] ->
        type = if guard == :throttle, do: "throttled", else: "circuit_open"

        own =
          if caught?(type, catching),
            do: [],
            else: [raised(type, guard_status(type), node, path)]

        own ++ children(node, path, catching)

      _choice_or_cache ->
        children(node, path, catching)
    end
  end

  defp children(node, path, catching) do
    node
    |> Node.children()
    |> Enum.flat_map(fn {segment, list} -> walk(list, path, segment, catching) end)
  end

  defp step_types(node, path) do
    if Step.policy(node) == "continue" do
      []
    else
      plugin = get(node, "plugin")
      settings = Flow.with_section_direction(get(node, "settings") || %{}, path)

      case StepKinds.fetch(plugin) do
        {:ok, module} ->
          declared =
            if function_exported?(module, :raises, 1),
              do: module.raises(settings),
              else: [:others]

          (declared ++ variables(module, settings))
          |> Enum.map(fn
            {type, status} -> {type, status}
            type -> {type, nil}
          end)
          |> declared_first()

        :error ->
          [{:others, nil}]
      end
    end
  end

  # Each type where it first appears, once per status its entries declare
  # (Validate API's request `validation` has three), or once with none: a
  # plain entry does not hide a `{type, status}` one.
  @doc false
  def declared_first(entries) do
    declared =
      Enum.group_by(
        for({type, status} when is_integer(status) <- entries, do: {type, status}),
        fn {type, _status} -> type end,
        fn {_type, status} -> status end
      )

    entries
    |> Enum.uniq_by(fn {type, _status} -> type end)
    |> Enum.flat_map(fn {type, status} ->
      case Map.get(declared, type) do
        nil -> [{type, status}]
        statuses -> statuses |> Enum.uniq() |> Enum.map(&{type, &1})
      end
    end)
  end

  defp variables(module, settings) do
    references? =
      function_exported?(module, :templates, 1) and
        Enum.any?(module.templates(settings), fn {text, _kind} -> text =~ "{{" end)

    if references?, do: ["unresolved_variable"], else: []
  end

  defp raised(type, declared, node, path) do
    %{
      type: type,
      status: status(type, declared, node),
      source: %{id: Node.id(node), path: path, plugin: get(node, "plugin")}
    }
  end

  # The client's status when nothing answers (`ErrorAnswer.status/1`).
  defp status(_type, declared, _node) when is_integer(declared), do: Integer.to_string(declared)
  defp status("http_status", nil, _node), do: "upstream 4xx, else 502"

  defp status(type, nil, node) do
    case {get(node, "plugin"), get(node, "settings")} do
      {"fail", %{"status" => status}} when is_integer(status) and status in 200..599 ->
        if status in [204, 205, 304], do: "500", else: Integer.to_string(status)

      # Raised on purpose without a status: the pipeline's own failure.
      {"fail", _settings} ->
        "500"

      # The proxy's own types answer their type's status. A type the step
      # names itself may carry a status of its own: a script's `fail(...)`
      # its fail status, else 500 as raised on purpose; a type a plugin
      # raises of its own answers 502.
      {_plugin, _settings} ->
        if type in @proxy_types,
          do: default_status(type),
          else: "its fail status, else 500 (502 for a plugin's own)"
    end
  end

  defp default_status(type),
    do: type |> Error.new("") |> ErrorAnswer.default_status() |> Integer.to_string()

  # What a Throttle or Circuit breaker container's refusal answers: the
  # status its plugin declares (`Guards.refusal_status/1`).
  defp guard_status(type), do: Guards.refusal_status(type)

  # The types a try's catches take for sure: a catch with no conditions
  # that does not propagate.
  defp try_catches(node) do
    node
    |> get("catches")
    |> List.wrap()
    |> Enum.filter(fn handler ->
      is_map(handler) and List.wrap(get(handler, "when")) == [] and
        get(handler, "then") not in ["propagate", :propagate]
    end)
    |> Enum.reduce(nil, fn handler, acc ->
      case get(handler, "errors") do
        errors when is_list(errors) and errors != [] -> merge(acc, Enum.map(errors, &to_string/1))
        _any -> :all
      end
    end)
  end

  defp merge(:all, _other), do: :all
  defp merge(_one, :all), do: :all
  defp merge(nil, other), do: other
  defp merge(one, nil), do: one
  defp merge(one, other), do: Enum.uniq(one ++ other)

  defp caught?(_type, :all), do: true
  defp caught?(:others, _catching), do: false
  defp caught?(type, catching) when is_list(catching), do: type in catching
  defp caught?(_type, nil), do: false

  defp get(map, "plugin") when is_map(map), do: Node.step_kind(map)
  defp get(map, "settings") when is_map(map), do: Node.settings(map)

  defp get(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, String.to_existing_atom(key)))

  defp get(_other, _key), do: nil
end
