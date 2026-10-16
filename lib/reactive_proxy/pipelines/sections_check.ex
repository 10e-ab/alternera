defmodule ReactiveProxy.Pipelines.SectionsCheck do
  @moduledoc """
  Checks and normalizes a pipeline's sections on a write
  (`Pipelines.Changes.ValidateSections` runs it). Pure: no database.

  Every node of every section, at every depth (`Pipelines.Node`):

    * a step must name an installed plugin whose `init/1` accepts its
      settings (with the direction its section gives it); its settings
      carry no `direction` (the section is its phase); its `on_error` is
      `"continue"` or `"fail"`; its `timeout_ms` is 1..600 000; its id,
      description and `enabled` as `Pipelines.Step` says;
    * Configuration only in On receive (its overrides are read before the
      upstream is dialled);
    * a `choice` holds at least one branch, each with at least one
      condition and a list of steps, and may hold `otherwise`; a `try`
      holds steps and at least one catch, each with a list of steps, a
      `then` of `continue` or `propagate`, and optional error types (slugs,
      or `*`) and conditions; containers carry no `on_error` and no
      `timeout_ms`, and no key the stored shape does not have;
    * branch and catch conditions use the pipeline match's vocabulary
      (`Pipelines.Condition`) plus `var`, `response_status`,
      `response_header` and `error` (`Pipelines.Matcher.node_matches?/2`);
      a body condition is refused (branch on a variable a body step
      wrote: a choice after a body step waits for the body), as is an
      unknown type;
      `response_status` and `response_header` only in On send and On
      error;
    * ids are unique across all sections and depths;
    * a step that only runs on the head (a Rewrite, a Configuration) is
      refused inside a choice that waits for the body, one after a body
      step (`Pipelines.Runner`), where it would never run.

  A message names the section and the node: `"on_receive step
  rewrite-1: …"`, or its path for a node without an id yet
  (`"on_receive step on_receive/2: …"`).

  The exemptions of the flat list stay, judged on the step's definition
  (`Step.definition/1`) against every step stored anywhere in the
  pipeline: a stored step whose plugin is not installed, not licensed, or
  now refuses its settings, may stay as it is, or move. An import keeps a
  step of a plugin that is not installed (`import?`).
  """

  require Logger

  alias ReactiveProxy.Pipelines.Condition
  alias ReactiveProxy.Pipelines.Matcher
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.Runner.Error
  alias ReactiveProxy.Pipelines.Sections
  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxy.Plugins

  @match_types ~w(path method header headers query protocol port client_ip proxy_user url boolean)
  @var_operators ~w(equals not_equals exists contains regex)
  @status_operators ~w(equals in_list class range)
  @error_fields ~w(type message step_id status attempt outputs step request response)
  @var_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  @doc "The pipeline match types a branch or catch condition may use (no body types)."
  @spec match_types() :: [String.t()]
  def match_types, do: @match_types

  @doc "The operators of a `var` (and `response_header` and `error`) condition."
  @spec var_operators() :: [String.t()]
  def var_operators, do: @var_operators

  @doc "The operators of a `response_status` condition."
  @spec status_operators() :: [String.t()]
  def status_operators, do: @status_operators

  @doc "The fields of the error an `error` condition may name."
  @spec error_fields() :: [String.t()]
  def error_fields, do: @error_fields

  @choice_keys ~w(id type description enabled branches otherwise)
  @try_keys ~w(id type description enabled steps catches)
  @branch_keys ~w(id description when steps)
  @catch_keys ~w(errors when steps then)

  @type errors :: [{atom(), String.t()}]

  @doc """
  Checks `sections` (section name → nodes, the sections the write
  changes; string or atom keys). `stored` holds the pipeline's stored
  sections, for the exemptions and the ids. Returns the normalized
  sections (only those given, string-keyed nodes, ids assigned) or the
  errors, each `{section, message}`.

  Options: `import?` (keep steps of plugins that are not installed),
  `unchanged` (the stored sections this write does not change, for the
  uniqueness of ids).
  """
  @spec check(map(), map(), keyword()) :: {:ok, map()} | {:error, errors()}
  def check(sections, stored, opts \\ []) do
    import? = Keyword.get(opts, :import?, false)
    stored_definitions = stored |> all_nodes() |> Node.steps_in() |> Enum.map(&definition/1)

    {normalized, errors} =
      Enum.reduce(Sections.keys(), {%{}, []}, fn section, {acc, errors} ->
        case fetch(sections, section) do
          :error ->
            {acc, errors}

          {:ok, nodes} when is_list(nodes) ->
            ctx = %{section: section, stored: stored_definitions, import?: import?}
            {nodes, node_errors} = check_list(nodes, Atom.to_string(section), nil, ctx)
            {Map.put(acc, Atom.to_string(section), nodes), errors ++ node_errors}

          {:ok, _other} ->
            {acc, errors ++ [{section, "#{section} must be a list of steps"}]}
        end
      end)

    unchanged = Keyword.get(opts, :unchanged, %{})
    errors = errors ++ id_errors(normalized, unchanged)
    errors = if errors == [], do: stranded_errors(normalized), else: errors

    case errors do
      [] ->
        {:ok, Step.assign_section_ids(normalized, stored)}

      errors ->
        {:error, errors}
    end
  end

  # A choice after a body step waits for the body (`Runner`): a step in it
  # that only runs on the head would never run. The runner's own
  # preparation says which (`stranded`), so the save and the walk agree.
  defp stranded_errors(normalized) do
    prepared =
      Runner.prepare(%{
        on_receive: Map.get(normalized, "on_receive", []),
        on_send: Map.get(normalized, "on_send", [])
      })

    for section <- [:on_receive, :on_send],
        Map.has_key?(normalized, Atom.to_string(section)),
        step <- prepared |> Map.get(section, []) |> Node.steps_in(),
        Map.has_key?(step, :stranded) do
      {section,
       "#{section} step #{Map.get(step, :id) || step.path}: this step runs on the head, but " <>
         "the choice it is in waits for the body, because a step before it runs in the body " <>
         "phase: move the step before that one, or write the header with a Transform"}
    end
  end

  defp fetch(map, section) do
    case Map.fetch(map, section) do
      {:ok, value} ->
        {:ok, value || []}

      :error ->
        with {:ok, value} <- Map.fetch(map, Atom.to_string(section)), do: {:ok, value || []}
    end
  end

  defp all_nodes(sections) when is_map(sections),
    do: Enum.flat_map(Sections.keys(), &Sections.get(sections, &1))

  defp all_nodes(_other), do: []

  defp definition(step) do
    case Step.normalize(step) do
      {:ok, normalized} -> Step.definition(normalized)
      :error -> step
    end
  end

  # ── nodes ──────────────────────────────────────────────────────────────

  defp check_list(nodes, parent, segment, ctx) do
    nodes
    |> Enum.with_index()
    |> Enum.map_reduce([], fn {node, index}, errors ->
      path = Node.child_path(parent, segment, index)
      {node, node_errors} = check_node(node, path, ctx)
      {node, errors ++ node_errors}
    end)
  end

  defp check_node(node, path, ctx) when is_map(node) do
    case Map.get(node, "type", Map.get(node, :type)) do
      nil ->
        check_step(node, path, ctx)

      type when type in ["choice", :choice] ->
        check_choice(stringify(node), path, ctx)

      type when type in ["try", :try] ->
        check_try(stringify(node), path, ctx)

      other ->
        {node,
         [
           {ctx.section,
            "#{label(node, path, ctx)}: unknown node type #{inspect(other)} (choice or try)"}
         ]}
    end
  end

  defp check_node(node, path, ctx),
    do:
      {node,
       [{ctx.section, "#{label(%{}, path, ctx)}: must be an object (a step, a choice or a try)"}]}

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp label(node, path, ctx) do
    "#{ctx.section} step #{(is_map(node) && Node.id(node)) || path}"
  end

  defp err(ctx, node, path, message), do: {ctx.section, "#{label(node, path, ctx)}: #{message}"}

  # ── containers ─────────────────────────────────────────────────────────

  defp check_choice(node, path, ctx) do
    errors = keys_errors(node, @choice_keys, path, ctx) ++ identity_errors(node, path, ctx)

    {branches, branch_errors} =
      case Map.get(node, "branches") do
        [_ | _] = branches ->
          branches
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {branch, index}, acc ->
            {branch, errs} = check_branch(branch, node, path, index, ctx)
            {branch, acc ++ errs}
          end)

        _ ->
          {[], [err(ctx, node, path, "a choice needs at least one branch")]}
      end

    # Branch ids tell the branches of one choice apart, so two cannot share one.
    duplicate_errors =
      branches
      |> Enum.map(&Map.get(&1, "id"))
      |> Enum.reject(&is_nil/1)
      |> Enum.frequencies()
      |> Enum.filter(fn {_id, n} -> n > 1 end)
      |> Enum.map(fn {id, _n} ->
        err(ctx, node, path, "two branches have the id #{inspect(id)}")
      end)

    branch_errors = branch_errors ++ duplicate_errors

    {otherwise, otherwise_errors} =
      case Map.get(node, "otherwise") do
        nil -> {nil, []}
        list when is_list(list) -> check_list(list, path, "otherwise", ctx)
        _ -> {nil, [err(ctx, node, path, "otherwise must be a list of steps")]}
      end

    node =
      node
      |> Map.take(@choice_keys)
      |> Map.put("type", "choice")
      |> Map.put("branches", branches)
      |> put_present("otherwise", otherwise)
      |> normalize_identity()

    {node, errors ++ branch_errors ++ otherwise_errors}
  end

  defp check_branch(branch, node, path, index, ctx) when is_map(branch) do
    branch = stringify(branch)
    where = "branch #{index + 1}"

    # A branch's optional id and description, checked as a node's are.
    identity_errors =
      [
        case Map.get(branch, "id") do
          nil -> nil
          id -> Step.id_error(id)
        end,
        case Map.get(branch, "description") do
          nil -> nil
          description -> Step.description_error(description)
        end
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&err(ctx, node, path, "#{where}: #{&1}"))

    errors = keys_errors(branch, @branch_keys, path, ctx, where) ++ identity_errors

    {conditions, condition_errors} =
      case Map.get(branch, "when") do
        [_ | _] = conditions ->
          {conditions, conditions_errors(conditions, node, path, ctx, where)}

        _ ->
          {[], [err(ctx, node, path, "#{where} needs at least one condition (when)")]}
      end

    {steps, step_errors} =
      case Map.get(branch, "steps", []) do
        list when is_list(list) -> check_list(list, path, "branch:#{index}", ctx)
        _ -> {[], [err(ctx, node, path, "#{where}'s steps must be a list")]}
      end

    checked =
      %{"when" => conditions, "steps" => steps}
      |> Map.merge(Map.take(branch, ["id", "description"]))
      |> normalize_identity()

    {checked, errors ++ condition_errors ++ step_errors}
  end

  defp check_branch(_branch, node, path, index, ctx),
    do:
      {%{"when" => [], "steps" => []},
       [err(ctx, node, path, "branch #{index + 1} must be an object")]}

  defp check_try(node, path, ctx) do
    errors = keys_errors(node, @try_keys, path, ctx) ++ identity_errors(node, path, ctx)

    {steps, step_errors} =
      case Map.get(node, "steps", []) do
        list when is_list(list) -> check_list(list, path, "try", ctx)
        _ -> {[], [err(ctx, node, path, "a try's steps must be a list")]}
      end

    {catches, catch_errors} =
      case Map.get(node, "catches") do
        [_ | _] = catches ->
          catches
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {handler, index}, acc ->
            {handler, errs} = check_catch(handler, node, path, index, ctx)
            {handler, acc ++ errs}
          end)

        _ ->
          {[], [err(ctx, node, path, "a try needs at least one catch")]}
      end

    node =
      node
      |> Map.take(@try_keys)
      |> Map.merge(%{"type" => "try", "steps" => steps, "catches" => catches})
      |> normalize_identity()

    {node, errors ++ step_errors ++ catch_errors}
  end

  defp check_catch(handler, node, path, index, ctx) when is_map(handler) do
    handler = stringify(handler)
    where = "catch #{index + 1}"
    errors = keys_errors(handler, @catch_keys, path, ctx, where)

    {types, type_errors} = catch_types(Map.get(handler, "errors"), node, path, ctx, where)
    {conditions, condition_errors} = catch_when(Map.get(handler, "when"), node, path, ctx, where)

    then_errors =
      if Map.get(handler, "then") in ["continue", "propagate"],
        do: [],
        else: [err(ctx, node, path, ~s(#{where}: then must be "continue" or "propagate"))]

    {steps, step_errors} =
      case Map.get(handler, "steps", []) do
        list when is_list(list) -> check_list(list, path, "catch:#{index}", ctx)
        _ -> {[], [err(ctx, node, path, "#{where}'s steps must be a list")]}
      end

    handler =
      %{"steps" => steps, "then" => Map.get(handler, "then")}
      |> put_present("errors", types)
      |> put_present("when", conditions)

    {handler, errors ++ type_errors ++ condition_errors ++ then_errors ++ step_errors}
  end

  defp check_catch(_handler, node, path, index, ctx),
    do:
      {%{"steps" => [], "then" => "continue"},
       [err(ctx, node, path, "catch #{index + 1} must be an object")]}

  defp catch_types(nil, _node, _path, _ctx, _where), do: {nil, []}

  defp catch_types(list, node, path, ctx, where) when is_list(list) do
    bad = Enum.reject(list, &(&1 == "*" or Error.valid_type?(&1)))

    {list,
     Enum.map(
       bad,
       &err(ctx, node, path, "#{where}: error type #{inspect(&1)} is not a slug (or *)")
     )}
  end

  defp catch_types(_other, node, path, ctx, where),
    do: {nil, [err(ctx, node, path, "#{where}: errors must be a list of error types")]}

  defp catch_when(nil, _node, _path, _ctx, _where), do: {nil, []}

  defp catch_when(list, node, path, ctx, where) when is_list(list),
    do: {list, conditions_errors(list, node, path, ctx, where)}

  defp catch_when(_other, node, path, ctx, where),
    do: {nil, [err(ctx, node, path, "#{where}: when must be a list of conditions")]}

  defp keys_errors(map, allowed, path, ctx, where \\ nil) do
    case Map.keys(map) -- allowed do
      [] ->
        []

      extra ->
        prefix = if where, do: "#{where}: ", else: ""

        [
          err(
            ctx,
            map,
            path,
            "#{prefix}#{Enum.join(Enum.sort(extra), ", ")} is not part of this node"
          )
        ]
    end
  end

  defp identity_errors(node, path, ctx) do
    [
      case Map.get(node, "id") do
        nil -> nil
        id -> Step.id_error(id)
      end,
      case Map.get(node, "description") do
        nil -> nil
        description -> Step.description_error(description)
      end,
      case Map.get(node, "enabled") do
        nil -> nil
        enabled -> Step.enabled_error(enabled)
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&err(ctx, node, path, &1))
  end

  # A container's id, description and enabled stored as a step's are.
  defp normalize_identity(node) do
    node
    |> update_present("id", &(&1 |> to_string() |> String.trim()))
    |> update_present("description", fn
      description when is_binary(description) ->
        description |> String.replace(["\r\n", "\r"], "\n") |> String.trim()

      other ->
        other
    end)
    |> Map.reject(fn
      {"enabled", true} -> true
      {"description", ""} -> true
      {"id", ""} -> true
      _ -> false
    end)
  end

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} when not is_nil(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # ── conditions ─────────────────────────────────────────────────────────

  defp conditions_errors(conditions, node, path, ctx, where) do
    conditions
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {condition, index} ->
      case condition_error(condition, ctx.section) do
        nil -> []
        message -> [err(ctx, node, path, "#{where}, condition #{index}: #{message}")]
      end
    end)
  end

  @doc """
  Why a branch or catch condition is refused in `section`, or nil when it
  is accepted.
  """
  @spec condition_error(term(), atom()) :: String.t() | nil
  def condition_error(%{"type" => type} = condition, section) when is_binary(type) do
    cond do
      Matcher.body_condition?(condition) ->
        "a branch or catch cannot be decided on a body; read the value into a variable " <>
          "with a body step and branch on the variable"

      type == "var" ->
        var_condition_error(condition)

      type == "response_status" ->
        status_condition_error(condition, section)

      type == "response_header" ->
        response_header_condition_error(condition, section)

      type == "error" ->
        error_condition_error(condition)

      type in @match_types ->
        match_condition_error(condition)

      true ->
        "unknown condition type #{inspect(type)}"
    end
  end

  def condition_error(%{} = _condition, _section), do: "a condition needs a type"
  def condition_error(_condition, _section), do: "a condition must be an object"

  defp var_condition_error(condition) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      not (is_binary(condition["name"]) and Regex.match?(@var_name, condition["name"])) ->
        "a variable condition needs a variable name"

      not (is_nil(condition["path"]) or is_binary(condition["path"])) ->
        "the path of a variable condition is text, like items.0.sku"

      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  defp response_header_condition_error(_condition, :on_receive),
    do: "a response header condition cannot be used in On receive: there is no response yet"

  defp response_header_condition_error(condition, _section) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      not (is_binary(condition["name"]) and String.trim(condition["name"]) != "") ->
        "a response header condition needs a header name"

      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  defp status_condition_error(_condition, :on_receive),
    do: "a response status condition cannot be used in On receive: there is no response yet"

  defp status_condition_error(condition, _section) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      operator not in @status_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@status_operators, ", ")}"

      is_nil(condition["value"]) or condition["value"] == "" ->
        "a response status condition needs a value"

      true ->
        nil
    end
  end

  defp error_condition_error(condition) do
    operator = Map.get(condition, "operator", "equals")

    cond do
      Map.get(condition, "name", "type") not in @error_fields ->
        "an error condition reads one of #{Enum.join(@error_fields, ", ")}"

      condition["name"] == "outputs" and
          not (is_binary(condition["key"]) and String.trim(condition["key"]) != "") ->
        "an error condition on outputs needs a key: the variable a To row writes, or its output"

      operator not in @var_operators ->
        "operator #{inspect(operator)} is not one of #{Enum.join(@var_operators, ", ")}"

      operator == "regex" and regex_error(condition["value"]) ->
        regex_error(condition["value"])

      true ->
        nil
    end
  end

  defp match_condition_error(condition) do
    case Condition.changeset(
           %ReactiveProxy.Pipelines.Condition{},
           condition
         ) do
      %{valid?: true} ->
        nil

      changeset ->
        Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} ->
          "#{field} #{message}"
        end)
    end
  end

  defp regex_error(pattern) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, _} -> nil
      {:error, {reason, _at}} -> "the pattern does not compile: #{reason}"
    end
  end

  defp regex_error(_pattern), do: "a regex condition needs a pattern"

  # ── steps ──────────────────────────────────────────────────────────────

  defp check_step(step, path, ctx) do
    case Step.normalize(step) do
      {:ok, step} ->
        errors =
          identity_errors(step, path, ctx) ++
            policy_errors(step, path, ctx) ++
            direction_errors(step, path, ctx) ++ section_errors(step, path, ctx)

        case plugin_errors(step, path, ctx) do
          [] -> {step, errors}
          plugin_errors -> {step, errors ++ plugin_errors}
        end

      :error ->
        {step,
         [
           err(
             ctx,
             step,
             path,
             ~s(must be an object with a "plugin", optional "settings", "id", "description", "enabled", "on_error" and "timeout_ms")
           )
         ]}
    end
  end

  defp policy_errors(step, path, ctx) do
    [
      case Map.get(step, "on_error") do
        nil -> nil
        policy -> Step.policy_error(policy)
      end,
      case Map.get(step, "timeout_ms") do
        nil -> nil
        ms -> Step.timeout_error(ms)
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&err(ctx, step, path, &1))
  end

  defp direction_errors(%{"settings" => %{"direction" => _}} = step, path, ctx),
    do: [err(ctx, step, path, "settings take no direction: the section is the step's phase")]

  defp direction_errors(_step, _path, _ctx), do: []

  # A plugin sits only in the sections its `sections/0` names. An unknown
  # plugin is `plugin_errors/3`'s to report.
  defp section_errors(%{"plugin" => id} = step, path, %{section: section} = ctx) do
    with {:ok, plugin} <- Plugins.fetch(id),
         sections = plugin.sections(),
         false <- section in sections do
      name = plugin.__plugin__().name
      [err(ctx, step, path, "a #{name} step runs in #{section_names(sections)} only")]
    else
      _ -> []
    end
  end

  defp section_errors(_step, _path, _ctx), do: []

  @section_labels %{on_receive: "On receive", on_send: "On send", on_error: "On error"}

  defp section_names(sections),
    do: Enum.map_join(sections, " and ", &Map.fetch!(@section_labels, &1))

  defp plugin_errors(%{"plugin" => id} = step, path, ctx) do
    case Plugins.fetch(id) do
      {:ok, plugin} ->
        with :ok <- init(plugin, step, ctx),
             :ok <- licensed(plugin, step, ctx) do
          []
        else
          {:error, message} -> [err(ctx, step, path, message)]
        end

      :error ->
        cond do
          ctx.import? ->
            Logger.warning(
              "Pipeline import keeps a step of plugin #{inspect(id)}, which is not installed; it will not run"
            )

            []

          stored?(step, ctx) ->
            []

          true ->
            [err(ctx, step, path, "plugin #{inspect(id)} is not installed")]
        end
    end
  end

  defp stored?(step, ctx), do: Step.definition(step) in ctx.stored

  # Checked with the direction the section gives the step, as the runner
  # prepares it. On error has none of its own: it is checked for the
  # request, where most plugins take the most.
  defp init(plugin, %{"settings" => settings} = step, ctx) do
    settings =
      if Map.get(plugin.__plugin__(), :directional, false) == true,
        do: Map.put(settings, "direction", Sections.direction(ctx.section) || "request"),
        else: settings

    case plugin.init(settings) do
      {:ok, _opts} ->
        :ok

      {:error, messages} ->
        message = Enum.join(messages, "; ")

        if stored?(step, ctx) do
          Logger.warning(
            "Pipeline write keeps a stored #{plugin.__plugin__().id} step as it was, " <>
              "although its plugin refuses it now: #{message}"
          )

          :ok
        else
          {:error, message}
        end
    end
  end

  defp licensed(plugin, step, ctx) do
    meta = plugin.__plugin__()

    cond do
      Plugins.licensed?(plugin) -> :ok
      stored?(step, ctx) -> :ok
      true -> {:error, "the #{meta.name} plugin needs the #{meta.feature} licence feature"}
    end
  end

  # ── ids ────────────────────────────────────────────────────────────────

  # Ids unique across every section the write gives and the stored ones it
  # does not change; a clash is the written node's (the stored ones were
  # checked when they were written).
  defp id_errors(normalized, unchanged) do
    stored_seen =
      Sections.keys()
      |> Enum.reject(&Map.has_key?(normalized, Atom.to_string(&1)))
      |> Enum.flat_map(fn section ->
        unchanged
        |> Sections.get(section)
        |> Node.flatten(Atom.to_string(section))
        |> Enum.flat_map(fn {node, path} -> stored_id(node, "#{section} step #{path}") end)
      end)
      |> Map.new()

    {errors, _seen} =
      normalized
      |> written_nodes()
      |> Enum.reduce({[], stored_seen}, &check_id/2)

    errors
  end

  defp stored_id(node, where) do
    case node_id(node) do
      nil -> []
      id -> [{id, where}]
    end
  end

  defp node_id(node) when is_map(node) do
    case Node.id(node) do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  defp node_id(_node), do: nil

  defp written_nodes(normalized) do
    Enum.flat_map(Sections.keys(), fn section ->
      case Map.fetch(normalized, Atom.to_string(section)) do
        {:ok, nodes} ->
          nodes
          |> Node.flatten(Atom.to_string(section))
          |> Enum.map(fn {node, path} -> {section, node, path} end)

        :error ->
          []
      end
    end)
  end

  # A written node's id against the ones seen so far.
  defp check_id({section, node, path}, {errors, seen}) do
    where = "#{section} step #{path}"

    case node_id(node) do
      nil ->
        {errors, seen}

      id ->
        case Map.fetch(seen, id) do
          {:ok, earlier} ->
            {errors ++ [{section, "#{where}: id #{inspect(id)} is already used by #{earlier}"}],
             seen}

          :error ->
            {errors, Map.put(seen, id, where)}
        end
    end
  end
end
