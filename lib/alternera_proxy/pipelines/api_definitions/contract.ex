defmodule AlterneraProxy.Pipelines.ApiDefinitions.Contract do
  @moduledoc """
  What a pipeline states about the operation it handles, as the drift
  report reads it:

    * `methods`: the methods of its enabled, not negated method
      condition, upper case, or nil without one;
    * `template`: its path template (`Pipelines.PathParams.template/1`),
      else its exact path (a path condition with the `equals` operator,
      a template without parameters; one with a `{` or `}` in it is not
      read as one), nil without either, and `path_params` its names;
    * `other_conditions`: the types of every other enabled condition, and
      of a negated method or path one: what a definition cannot express;
    * `request` and `response`: the body contract of each side (below);
    * `name`, `description`, `access_scopes`.

  The drift report reads the bodies across the whole matched chain
  (`chain_sides/1`, by these rules within each pipeline); Generate and Add
  to the definition read one pipeline.

  A side's contract is the first enabled Validate JSON step of that side
  in the pipeline's top-level steps, failing on a mismatch (On mismatch:
  Fail, the default), before any top-level step that changes the body
  (Transform, Set, Script, Map, or any step whose plugin says it writes
  that side's body, `StepAnalysis.writes/2`; a Transform, Set, Script or
  Map whose plugin says it writes other parts, a Script that only sets
  context, does not count).
  The request side is Before, or the own
  Implementation steps (an answer-only pipeline); the response side is
  After. A step's section is its side: its settings name no direction. A
  contract is `{:contract, schema}` (the step's `schema`, or for the
  response its `schemas` by status), or `{:definition, name}` for a
  Validate API definition step that checks that side's body against the
  definition `name`. `{:not_contract, reason}` says why a
  step that is there does not count: it is inside a container
  (a choice, a try, a For each), fails nothing (On mismatch: Continue), comes after a
  step that changes the body, or (Validate API definition) does not check
  the body. `:none` is no such step of that side at all. A Validate API
  definition step counts as Validate JSON does, its settings' `body`
  saying whether it checks the body (on unless `false`).
  """

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PathParams
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.StepKinds

  @validate "validate"
  @validate_api "validate_api"
  @body_changers ~w(transform set script map)
  @respond "respond"

  @type side ::
          {:contract, map()} | {:definition, String.t()} | {:not_contract, String.t()} | :none

  @type owned :: {side(), map() | nil}

  @type t :: %{
          methods: [String.t()] | nil,
          template: String.t() | nil,
          path_params: [String.t()],
          other_conditions: [String.t()],
          request: side(),
          response: side(),
          name: String.t(),
          description: String.t() | nil,
          access_scopes: [String.t()]
        }

  @doc "What `pipeline` states (see the moduledoc)."
  @spec of(map()) :: t()
  def of(pipeline) do
    conditions = enabled_conditions(Map.get(pipeline, :conditions))
    sections = Flow.sections(pipeline)
    template = PathParams.template(conditions)
    # The exact path stands for the template only without one; then it is
    # the one read as the path, and any other path condition still counts.
    exact = if template, do: nil, else: Enum.find(conditions, &exact_path_of/1)

    %{
      methods: methods(conditions),
      template: template || (exact && exact_path_of(exact)),
      path_params: PathParams.names(conditions),
      other_conditions: other_conditions(conditions, exact),
      request: request_side(sections),
      response: side(sections["after"] || [], "response"),
      name: pipeline.name,
      description: Map.get(pipeline, :description),
      access_scopes: List.wrap(Map.get(pipeline, :access_scopes))
    }
  end

  defp exact_path_of(%{"type" => "path", "operator" => "equals"} = condition) do
    case Map.get(condition, "pattern") || Map.get(condition, "value") do
      "/" <> _ = path ->
        if not Matching.negated?(condition) and not String.contains?(path, ["{", "}"]),
          do: path

      _other ->
        nil
    end
  end

  defp exact_path_of(_condition), do: nil

  defp enabled_conditions(conditions) when is_list(conditions),
    do: Enum.reject(conditions, &(Map.get(&1, "enabled") in [false, "false"]))

  defp enabled_conditions(_conditions), do: []

  defp methods(conditions) do
    Enum.find_value(conditions, fn
      %{"type" => "method"} = condition ->
        if not Matching.negated?(condition), do: method_values(condition["value"])

      _other ->
        nil
    end)
  end

  defp method_values(value) when is_binary(value) do
    value
    |> String.split([",", " "], trim: true)
    |> Enum.map(&String.upcase/1)
  end

  defp method_values(values) when is_list(values),
    do: values |> Enum.filter(&is_binary/1) |> Enum.map(&String.upcase/1)

  defp method_values(_value), do: nil

  defp other_conditions(conditions, exact) do
    conditions
    |> Enum.reject(fn condition ->
      condition == exact or
        (not Matching.negated?(condition) and
           (condition["type"] == "method" or PathParams.template_condition?(condition)))
    end)
    |> Enum.map(fn condition ->
      type = to_string(condition["type"] || "condition")
      if Matching.negated?(condition), do: "not " <> type, else: type
    end)
    |> Enum.uniq()
  end

  @doc """
  The body contract of each side of a matched `chain` (outermost first,
  the endpoint last, as `ApiDefinitions.Links` gives it), with the
  pipeline that holds it: `%{request: {side, pipeline}, response: {side,
  pipeline}}`, the pipeline nil for `:none`.

  Each side is read from the client's end: the request side in the order
  the Before sections run (outermost first, the endpoint's own
  Implementation steps last), the response side in the order the client
  meets the After sections (outermost first; they run innermost first, and
  an On error's answer passes through the After of every pipeline outside
  it). The first pipeline with a contract on that side, or a check that is
  not one (`{:not_contract, reason}`), decides it, by `of/1`'s rules within
  that pipeline. A contract behind a pipeline that changes the body in
  between (a step anywhere in that side of it that writes the body, by
  the rule above, or a Respond on the response side) does not count: the client's body is not the one it checks.
  """
  @spec chain_sides([map()]) :: %{request: owned(), response: owned()}
  def chain_sides(chain) do
    %{
      request: across(chain, &request_reading/1),
      response: across(chain, &response_reading/1)
    }
  end

  defp request_reading(pipeline) do
    sections = Flow.sections(pipeline)
    own = own_steps(sections["implementation"] || [])

    {request_side(sections),
     changes_body?(sections["before"] || [], "request") or changes_body?(own, "answer")}
  end

  defp response_reading(pipeline) do
    steps = Flow.sections(pipeline)["after"] || []
    {side(steps, "response"), changes_body?(steps, "response")}
  end

  defp across(pipelines, reading) do
    Enum.reduce_while(pipelines, {{:none, nil}, nil}, fn pipeline, {none, changed_by} ->
      case reading.(pipeline) do
        {:none, true} -> {:cont, {none, changed_by || pipeline}}
        {:none, false} -> {:cont, {none, changed_by}}
        {found, _changes?} -> {:halt, {{behind(found, changed_by), pipeline}, changed_by}}
      end
    end)
    |> elem(0)
  end

  defp behind(found, nil), do: found
  defp behind({:not_contract, _reason} = found, _changed_by), do: found

  defp behind(_found, changed_by),
    do: {:not_contract, "pipeline #{changed_by.name} changes the body between it and the client"}

  # Anywhere in the steps, containers included; a Respond replaces the
  # response's body.
  defp changes_body?(steps, direction) do
    Enum.any?(steps, fn node ->
      not Node.disabled?(node) and
        ((direction == "response" and Node.step_kind(node) == @respond) or
           body_changer?(node, direction) or
           node
           |> Node.children()
           |> Enum.any?(fn {_segment, list} -> changes_body?(list, direction) end))
    end)
  end

  # A step that, with its settings on this side, writes that side's body:
  # what its plugin says it writes (`StepAnalysis.writes/2`), so a Script
  # that sets context or a Set of a header leaves the body alone. A
  # Transform, Set, Script or Map whose plugin does not say is taken to
  # write it; any other step that does not say, not.
  defp body_changer?(node, direction) do
    kind = Node.step_kind(node)

    if Node.type(node) == :step and is_binary(kind) and not validate?(node) do
      settings = directed(kind, Node.settings(node), direction)

      case StepAnalysis.writes(%{"plugin" => kind, "settings" => settings}, direction) do
        nil -> kind in @body_changers
        parts -> body_part(direction) in parts
      end
    else
      false
    end
  end

  # A directional plugin's stored settings name no direction (its section
  # is its side), and what it writes depends on one: given as the runner
  # and the editor give it (`Runner.Prepare.side_direction/2`).
  defp directed(kind, settings, direction) do
    case StepKinds.fetch(kind) do
      {:ok, plugin} ->
        if Map.get(StepKinds.meta(plugin), :directional, false) == true,
          do: Map.put(settings, "direction", direction),
          else: settings

      :error ->
        settings
    end
  end

  defp body_part("response"), do: :response_body
  defp body_part(_request_or_answer), do: :request_body

  defp request_side(sections) do
    case side(sections["before"] || [], "request") do
      :none -> side(own_steps(sections["implementation"] || []), "answer")
      found -> found
    end
  end

  # The Implementation's own steps: none when it is a pivot.
  defp own_steps(implementation) do
    if Flow.pivot_kind(implementation), do: [], else: implementation
  end

  defp side(steps, direction) do
    case top_level(steps, direction) do
      :none -> if nested?(steps), do: nested(), else: :none
      found -> found
    end
  end

  defp top_level(steps, direction) do
    Enum.reduce_while(steps, {:clean, :none}, fn step, {state, _found} ->
      cond do
        Node.disabled?(step) ->
          {:cont, {state, :none}}

        validate?(step) ->
          {:halt, {state, contract(step, state)}}

        body_changer?(step, direction) ->
          {:cont, {:changed, :none}}

        true ->
          {:cont, {state, :none}}
      end
    end)
    |> elem(1)
  end

  defp validate?(step), do: Node.step_kind(step) in [@validate, @validate_api]

  defp contract(_step, :changed),
    do: {:not_contract, "it comes after a step that changes the body"}

  defp contract(step, :clean) do
    if Node.step_kind(step) == @validate_api,
      do: definition_contract(Node.settings(step)),
      else: schema_contract(Node.settings(step))
  end

  defp definition_contract(settings) do
    cond do
      settings["on_invalid"] == "continue" ->
        {:not_contract, "it does not fail on a mismatch (On mismatch: Continue)"}

      settings["body"] == false ->
        {:not_contract, "its Validate API definition does not check the body"}

      is_binary(settings["api_definition"]) and settings["api_definition"] != "" ->
        {:definition, settings["api_definition"]}

      true ->
        {:not_contract, "its Validate API definition names no definition"}
    end
  end

  defp schema_contract(settings) do
    cond do
      settings["on_invalid"] == "continue" ->
        {:not_contract, "it does not fail on a mismatch (On mismatch: Continue)"}

      is_map(settings["schemas"]) ->
        {:contract, %{"by_status" => settings["schemas"]}}

      is_map(settings["schema"]) ->
        {:contract, settings["schema"]}

      true ->
        {:not_contract, "it has no schema"}
    end
  end

  defp nested?(steps) do
    Enum.any?(steps, fn node ->
      node |> Node.children() |> Enum.any?(fn {_segment, list} -> walk?(list) end)
    end)
  end

  defp walk?(steps) do
    Enum.any?(steps, fn node ->
      (not Node.disabled?(node) and validate?(node)) or
        node |> Node.children() |> Enum.any?(fn {_segment, list} -> walk?(list) end)
    end)
  end

  defp nested,
    do:
      {:not_contract,
       "it is inside a container (a choice, a try, a For each), not a top-level step"}
end
