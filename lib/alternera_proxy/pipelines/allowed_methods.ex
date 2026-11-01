defmodule AlterneraProxy.Pipelines.AllowedMethods do
  @moduledoc """
  The methods a request's path would be answered with: the methods of the
  pipelines that end the matched set and whose conditions all hold for
  the request except their method condition. A step reads them as
  `${allowed_methods}` (`"GET, POST"`) or a script as
  `req.allowed_methods`, so one last-resort pipeline with no per-API data
  can answer `405 Method Not Allowed` with an `Allow` header where the
  path exists under another method, and `404` where it does not.

  A pipeline counts when it ends the matched set (its Implementation is an
  Upstream or its own steps, `Pipelines.Flow`; an empty one is own steps
  that make no response, and counts too), has at least one enabled
  `method` condition that is not negated, has no condition on the request
  body (the body is not known when a head-time step reads the list), and
  matches the request once its method conditions are taken away
  (`Matcher.matches?/2`: the host pattern with its port, and every other
  condition). Its methods are its method conditions' values, `{{NAME}}`
  resolved as the matcher resolves it, upcased: a list value is any of
  its methods, and two method conditions allow only the methods both
  name. A pipeline without a method condition matches every method and
  never contributes; a negated method condition ("anything but DELETE")
  is no list an `Allow` header can carry, so its pipeline does not
  contribute either. The result is de-duplicated, in pipeline priority
  order, and implies no `HEAD`.

  A pipeline whose Implementation is a Continue never contributes: its
  match says the request goes on, not that anything answers the path. A
  wrapper limited to `GET` on `/health$` would otherwise list `GET` for
  `/any-api/health`, which no endpoint serves and which a `GET` then
  reaches the last-resort pipeline with as well. Behind a last-resort
  pipeline with no conditions no Continue reaches the upstream, so the
  rule loses a method only where the reading pipeline has a method
  condition of its own that the Continue's method fails (a "not GET"
  pipeline behind a `GET` Continue that goes on to the upstream); such a
  pipeline writes its `Allow` out.

  The pipelines are the set the request was evaluated against, named by
  the request's `:pipeline_set` (`Pipelines.Evaluator`: the compiled
  module, or `:interpreted`): a compiled module's own
  (`match_definitions/0`, what it was compiled from) or the tenant's
  enabled pipelines from the interpreted cache
  (`Engine.tenant_pipelines/1`), which is also what a request without
  the key reads (the preview, a step run on its own). Both go through
  `candidates/2`, so compiled and interpreted evaluation agree by
  construction.

  Nothing computes the list until a step reads it: a template holding
  `${allowed_methods}` or a script naming `req.allowed_methods`. A request
  a pipeline answers pays nothing for it.
  """

  require Logger

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Private

  @doc """
  The allowed methods for `request` (a request map, or the data a template
  resolves against): the pipeline set its `:pipeline_set` names, else the
  tenant's from its `:tenant_id`; `[]` without either. A compiled module
  that raises is logged and reads as `[]`, so the step answers as if no
  pipeline knew the path.
  """
  @spec for_request(map() | nil) :: [String.t()]
  def for_request(request) when is_map(request) do
    case definitions(request) do
      {:ok, pipelines} -> candidates(pipelines, request)
      :none -> []
    end
  end

  def for_request(_request), do: []

  @doc "The list as the `Allow` header and `${allowed_methods}` write it: `\"GET, POST\"`."
  @spec header_value([String.t()]) :: String.t()
  def header_value(methods), do: Enum.join(methods, ", ")

  @doc """
  The allowed methods among `pipelines` (maps with `:host_pattern`,
  `:conditions` and `:priority`, and the Implementation or `continue?`:
  the interpreted cache's entries or a compiled module's
  `match_definitions/0`) for `request`.
  """
  @spec candidates([map()], map()) :: [String.t()]
  def candidates(pipelines, request) when is_list(pipelines) and is_map(request) do
    pipelines
    |> Enum.sort_by(&(Map.get(&1, :priority) || 100))
    |> Enum.reject(&continue?/1)
    |> Enum.flat_map(&pipeline_methods(&1, request))
    |> Enum.uniq()
  end

  @doc """
  Whether a pipeline's Implementation is a Continue, so it does not end
  the matched set: a compiled module's `match_definitions/0` entry says
  so in `continue?`, a pipeline with its sections from its Implementation
  (`Flow.pivot_kind/1`), with atom or string keys. The compiler fills
  `continue?` with this function, so the two agree.
  """
  @spec continue?(map()) :: boolean()
  def continue?(%{continue?: continue?}) when is_boolean(continue?), do: continue?
  def continue?(pipeline) when is_map(pipeline), do: Flow.pivot_kind(pipeline) == :continue

  defp definitions(%{pipeline_set: module} = request)
       when is_atom(module) and module not in [nil, :interpreted] do
    {:ok, module.match_definitions()}
  rescue
    error ->
      Logger.error(
        "Allowed methods: compiled pipelines #{inspect(module)} raised " <>
          "#{inspect(error)} for tenant #{inspect(Map.get(request, :tenant_id))}; " <>
          "answering no allowed methods"
      )

      :none
  end

  defp definitions(request) do
    case Map.get(request, :tenant_id) do
      tenant_id when is_binary(tenant_id) -> {:ok, Engine.tenant_pipelines(tenant_id)}
      _none -> :none
    end
  end

  defp pipeline_methods(pipeline, request) do
    conditions = Matching.conditions(Map.get(pipeline, :conditions))
    {methods, rest} = Enum.split_with(conditions, &(Map.get(&1, "type") == "method"))

    with [_ | _] <- methods,
         false <- Enum.any?(methods, &Matching.negated?/1),
         false <- Enum.any?(rest, &Matcher.body_condition?/1),
         # A private pipeline matches no request (`Pipelines.Private`).
         false <- Private.private?(pipeline),
         true <-
           Matcher.matches?(
             %{host_pattern: Map.get(pipeline, :host_pattern), conditions: rest},
             request
           ) do
      variables = Matcher.condition_variables(methods, request)

      methods
      |> Enum.map(&condition_methods(&1, variables))
      |> Enum.reduce(&intersect/2)
    else
      _no -> []
    end
  end

  defp condition_methods(condition, variables) do
    case Matching.substitute_variables(condition, variables) |> Map.get("value") do
      values when is_list(values) -> values
      value -> [value]
    end
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.upcase/1)
    |> Enum.uniq()
  end

  # The second condition's methods kept in the first's order.
  defp intersect(later, earlier), do: Enum.filter(earlier, &(&1 in later))
end
